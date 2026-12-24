import Foundation

/// Reading the configuration a Git command would use, submodules included.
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
        if entries.contains(where: { $0.isRepository && $0.key == "core.worktree" }) {
            // Git started in that folder must find this same repository. In
            // any other folder it finds none, or another one.
            let question = ["rev-parse", "--show-toplevel", "--absolute-git-dir"]
            guard case let .printed(here) = ask(["-C", checkout] + question, baseEnvironment(base)) else {
                return .unavailable
            }
            let workTree = String(decoding: here.prefix { $0 != 0x0A }, as: UTF8.self)
            switch ask(["-C", workTree] + question, baseEnvironment(base)) {
            case .unfinished: return .unavailable
            case let .printed(there) where there == here: break
            case .failed, .printed: return .unusable
            }
        }
        guard entersSubmodules(arguments) else { return own }

        var folders = [checkout]
        // By real path: a submodule reached through a link to a folder above
        // it would otherwise lead back to itself for ever.
        var seen: Set<String> = [realPath(checkout)]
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
                    let path = folder + "/" + submodule
                    // Git enters only a folder that has its own `.git`.
                    guard FileManager.default.fileExists(atPath: path + "/.git"),
                          seen.insert(realPath(path)).inserted else { continue }
                    switch ask(["-C", path, "--git-dir=.git"] + listing, baseEnvironment(base)) {
                    case .unfinished:
                        return .unavailable
                    case .failed:
                        // Git reports the same fault when it enters.
                        continue
                    case let .printed(listed):
                        guard case let .entries(nested) = parse(listing: listed) else { return .unusable }
                        // The file monitor is one setting for every
                        // repository, so the checkout's own choice stands.
                        entries += nested.filter { $0.isRepository && $0.key != "core.fsmonitor" }
                    }
                    folders.append(path)
                }
            }
        }
        return .entries(entries)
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
