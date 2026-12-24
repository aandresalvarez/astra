import Foundation

/// Environment variables git uses to scope an invocation to one specific
/// repository (the set `git rev-parse --local-env-vars` reports). Git exports
/// these to every hook and child process, so a `git`/shell subprocess spawned
/// from inside a hook (or from a process descended from one, e.g. `swift test`
/// launched by `script/prepush.sh`) silently inherits them. Any caller that
/// targets a directory via an explicit path (`-C repoPath`, `currentDirectoryURL`)
/// rather than relying on git's own discovery must strip these first, or an
/// inherited `GIT_DIR` overrides that path and redirects the child at whatever
/// repository the ambient environment points to instead — e.g. `git init --bare`
/// in a disposable test fixture silently reinitializing the real shared repo as
/// bare (`core.bare = true`), corrupting `.git/config` for every worktree.
public enum GitLocalEnvironment {
    public static let variableNames: Set<String> = [
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_CONFIG",
        "GIT_CONFIG_PARAMETERS",
        "GIT_CONFIG_COUNT",
        "GIT_OBJECT_DIRECTORY",
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_IMPLICIT_WORK_TREE",
        "GIT_GRAFT_FILE",
        "GIT_INDEX_FILE",
        "GIT_NO_REPLACE_OBJECTS",
        "GIT_REPLACE_REF_BASE",
        "GIT_PREFIX",
        "GIT_SHALLOW_FILE",
        "GIT_COMMON_DIR"
    ]

    public static func scrubbing(_ environment: [String: String]) -> [String: String] {
        environment.filter { !variableNames.contains($0.key) }
    }
}
