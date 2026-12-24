import Foundation

/// Reading the configuration a Git command would use, submodules included.
///
/// `git status`, `diff`, `add -A`, a checkout and a fetch start Git again
/// inside every populated submodule, where that submodule's own configuration
/// can name programs too. A submodule needs no `.gitmodules` file: anything
/// that can write the checkout can add one to the index. Git passes the
/// settings in the environment on to those commands, so naming a submodule's
/// drivers once, next to the repository's own, covers it.
///
/// Git also keeps the repository of a submodule that is not checked out, in
/// its own `modules` folder. A checkout or an update brings it back with the
/// configuration it has there, and a fetch can start in it.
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
        guard case var .entries(entries) = own, entersSubmodules(arguments) else { return own }

        /// Adds what one submodule's own file says; an answer ends the search.
        func add(_ repository: [String]) -> Configuration? {
            // The work tree is named because a kept repository's own can be
            // gone, and Git would then list nothing.
            switch ask(repository + ["--work-tree=."] + listing, baseEnvironment(base)) {
            case .unfinished:
                return .unavailable
            case .failed:
                // Git reports the same fault when it opens it.
                return nil
            case let .printed(listed):
                guard case let .entries(nested) = parse(listing: listed) else { return .unusable }
                // The file monitor is one setting for every repository, so
                // the checkout's own choice stands.
                entries += nested.filter { $0.isRepository && $0.key != "core.fsmonitor" }
                return nil
            }
        }

        var folders = [checkout]
        // By real path: a submodule reached through a link to a folder above
        // it would otherwise lead back to itself for ever.
        var seen: Set<String> = [realPath(checkout)]
        while let folder = folders.popLast() {
            let isCheckout = folder == checkout
            if opensKeptSubmodules(arguments) {
                let question = keptSubmodulesArguments(folder: folder, isCheckout: isCheckout)
                switch ask(question, baseEnvironment(base)) {
                case .unfinished:
                    return .unavailable
                case .failed:
                    break
                case let .printed(path):
                    guard let kept = keptRepositories(in: resolve(path, from: folder), seen: &seen) else {
                        return .unavailable
                    }
                    for repository in kept {
                        if let end = add(["-C", repository, "--git-dir=."]) { return end }
                    }
                }
            }
            let question = plan(
                configuration: .entries(entries),
                arguments: submoduleListingArguments(folder: folder, isCheckout: isCheckout),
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
                    if let end = add(["-C", path, "--git-dir=.git"]) { return end }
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

    /// Commands that enter submodules but open none that is not checked out.
    /// Any other command, and a program such as `gh`, may.
    private static let commandsThatOpenNoKeptSubmodule: Set<String> = [
        "add", "apply", "blame", "commit", "describe", "diff", "diff-files", "diff-index", "diff-tree", "show", "status",
        "update-index", "update-ref"
    ]

    static func opensKeptSubmodules(_ arguments: [String]) -> Bool {
        guard let command = commandIndex(in: arguments) else { return true }
        return !commandsThatOpenNoKeptSubmodule.contains(arguments[command])
    }

    /// Where the repository of `folder` keeps its submodules' repositories. A
    /// linked worktree has a folder of its own.
    private static func keptSubmodulesArguments(folder: String, isCheckout: Bool) -> [String] {
        ["-C", folder] + (isCheckout ? [] : ["--git-dir=.git", "--work-tree=."]) + ["rev-parse", "--git-path", "modules"]
    }

    private static func resolve(_ printed: Data, from folder: String) -> String {
        let line = printed.last == 0x0A ? printed.dropLast() : printed
        let path = String(decoding: line, as: UTF8.self)
        return path.hasPrefix("/") ? path : folder + "/" + path
    }

    /// Every repository stored under `modules`, those their own submodules
    /// keep included. A name may hold slashes, so a folder that is no
    /// repository is searched too. Nil when there is more than any project
    /// has, such as a link to the whole disk.
    private static func keptRepositories(in modules: String, seen: inout Set<String>) -> [String]? {
        var repositories: [String] = []
        var folders = [modules]
        var searched = 0
        while let folder = folders.popLast() {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder),
                  seen.insert(realPath(folder)).inserted else { continue }
            searched += 1
            guard searched <= 2_000 else { return nil }
            // Asked of the disk, which may not tell `HEAD` from `head`, and of
            // the entry itself: it may be a link that leads nowhere.
            if (try? FileManager.default.attributesOfItem(atPath: folder + "/HEAD")) != nil {
                repositories.append(folder)
                folders.append(folder + "/modules")
            } else {
                folders += names.map { folder + "/" + $0 }
            }
        }
        return repositories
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
