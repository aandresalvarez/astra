import Foundation

/// Reading the configuration a Git command would use, with that of every
/// other repository or worktree the command starts Git in.
///
/// `git status`, `diff`, `add -A`, a checkout and a fetch start Git again
/// inside every populated submodule, where that submodule's own configuration
/// can name programs too. A submodule needs no `.gitmodules` file: anything
/// that can write the checkout can add one to the index. Git passes the
/// settings in the environment on to those commands, so naming a submodule's
/// drivers once, next to the repository's own, covers it. The repository Git
/// keeps for a submodule that is not checked out is not read: `overrides`
/// switches off what would open one.
extension HostGitSafety {
    /// How one Git question ended.
    public enum Answer: Equatable, Sendable {
        case printed(Data)
        /// Git ran and reported failure.
        case failed
        /// Git did not start, or was stopped before it ended.
        case unfinished
    }

    /// The configuration for `arguments` in `checkout`. `ask` starts Git with
    /// the arguments and environment it is given. Callers bring their own
    /// launcher; the questions and what follows from the answers are here.
    public static func configuration(
        checkout: String,
        arguments: [String],
        environment base: [String: String],
        ask: (_ arguments: [String], _ environment: [String: String]) -> Answer
    ) -> Configuration {
        // Empty means the folder this process is in.
        let checkout = checkout.isEmpty ? "." : checkout
        guard case let .printed(listed) = ask(listingArguments(checkout: checkout), baseEnvironment(base)) else {
            return .unavailable
        }
        let own = parse(listing: listed)
        guard case var .entries(entries) = own else { return own }
        if let refusal = refusedWorkTree(["-C", checkout], entries: entries, environment: base, ask: ask) { return refusal }
        guard entersSubmodules(arguments) else { return own }
        // The new worktree has another folder and another branch, so a file
        // included for those takes effect there and is not listed here.
        if addsWorktree(arguments), entries.contains(where: { $0.isRepository && $0.key.hasPrefix("includeif.") }) {
            return .unusable
        }

        var folders = [checkout]
        // By real path: a submodule reached through a link to a folder above
        // it would otherwise lead back to itself for ever.
        var seen: Set<String> = [realPath(checkout)]
        /// Adds what the repository at `path` names. Returns a reason to stop.
        func add(_ path: String) -> Configuration? {
            // Git enters only a folder that has its own `.git`.
            guard FileManager.default.fileExists(atPath: path + "/.git"),
                  seen.insert(realPath(path)).inserted else { return nil }
            let repository = ["-C", path, "--git-dir=.git"]
            switch ask(repository + listing, baseEnvironment(base)) {
            case .unfinished:
                return .unavailable
            case .failed:
                // Git reports the same fault when it enters.
                return nil
            case let .printed(listed):
                guard case let .entries(nested) = parse(listing: listed) else { return .unusable }
                if let refusal = refusedWorkTree(repository, entries: nested, environment: base, ask: ask) { return refusal }
                // The file monitor is one setting for every repository, so
                // the checkout's own choice stands.
                entries += nested.filter { $0.isRepository && $0.key != "core.fsmonitor" }
                folders.append(path)
                return nil
            }
        }
        if let removed = removedWorktree(arguments, in: checkout), let refusal = add(removed) { return refusal }

        while let folder = folders.popLast() {
            let question = plan(
                configuration: .entries(entries),
                arguments: submoduleListingArguments(folder: folder, isCheckout: folder == checkout),
                environment: base
            )
            switch ask(question.arguments, question.environment) {
            case .unfinished:
                return .unavailable
            case .failed:
                // Not a repository with a work tree, so nothing to enter. A
                // damaged index stops the command itself too.
                continue
            case let .printed(index):
                for submodule in submodulePaths(inIndex: index) {
                    if let refusal = add(folder + "/" + submodule) { return refusal }
                }
            }
        }
        return .entries(entries)
    }

    /// Why a repository that sets `core.worktree` cannot be used, or nil. Git
    /// started in the folder it names must find that same repository. In any
    /// other folder it finds none, or another one.
    private static func refusedWorkTree(
        _ repository: [String],
        entries: [ConfigEntry],
        environment base: [String: String],
        ask: (_ arguments: [String], _ environment: [String: String]) -> Answer
    ) -> Configuration? {
        guard entries.contains(where: { $0.isRepository && $0.key == "core.worktree" }) else { return nil }
        let question = ["rev-parse", "--show-toplevel", "--absolute-git-dir"]
        guard case let .printed(here) = ask(repository + question, baseEnvironment(base)) else { return .unavailable }
        let workTree = String(decoding: here.prefix { $0 != 0x0A }, as: UTF8.self)
        switch ask(["-C", workTree] + repository.dropFirst(2) + question, baseEnvironment(base)) {
        case .unfinished: return .unavailable
        case let .printed(there) where there == here: return nil
        case .failed, .printed: return .unusable
        }
    }

    static func addsWorktree(_ arguments: [String]) -> Bool {
        guard let command = commandIndex(in: arguments) else { return false }
        return arguments[command...].starts(with: ["worktree", "add"])
    }

    /// `git worktree remove <folder>` first runs `git status` in that folder,
    /// which can have settings of its own (`config.worktree`).
    static func removedWorktree(_ arguments: [String], in checkout: String) -> String? {
        guard let command = commandIndex(in: arguments), arguments[command...].starts(with: ["worktree", "remove"]),
              let folder = arguments[(command + 2)...].last(where: { !$0.hasPrefix("-") }) else { return nil }
        return folder.hasPrefix("/") ? folder : checkout + "/" + folder
    }

    /// Commands that never start Git inside a submodule, checked on Git
    /// 2.54. Any other command, and a program such as `gh`, may.
    private static let commandsThatStayOut: Set<String> = [
        "branch", "cat-file", "check-ignore", "config", "for-each-ref", "hash-object", "log", "ls-files", "ls-remote",
        "ls-tree", "merge-base", "reflog", "rev-list", "rev-parse", "show-ref", "symbolic-ref", "write-tree"
    ]

    public static func entersSubmodules(_ arguments: [String]) -> Bool {
        guard let command = commandIndex(in: arguments) else { return true }
        return !commandsThatStayOut.contains(arguments[command])
    }

    /// The whole index, also when `checkout` is a folder inside the
    /// repository; the paths come back relative to that folder.
    private static func submoduleListingArguments(folder: String, isCheckout: Bool) -> [String] {
        // A submodule's `.git` is named, or Git would look in the folders
        // above when it is not a repository.
        ["-C", folder] + (isCheckout ? [] : ["--git-dir=.git", "--work-tree=."]) + ["ls-files", "--stage", "-z", "--", ":/"]
    }

    /// The entries with the mode of a submodule:
    /// `160000 <object> <stage> TAB <path> NUL`.
    static func submodulePaths(inIndex index: Data) -> [String] {
        let mode = Data("160000 ".utf8)
        return index.split(separator: 0).compactMap { entry in
            guard entry.starts(with: mode), let tab = entry.firstIndex(of: 0x09) else { return nil }
            // A path that is not UTF-8 cannot exist on a Mac's disk.
            return String(data: Data(entry[entry.index(after: tab)...]), encoding: .utf8)
        }
    }

    private static func realPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
