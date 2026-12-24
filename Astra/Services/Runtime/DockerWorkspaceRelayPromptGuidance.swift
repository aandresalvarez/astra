import Foundation
import WorkspaceToolSupport

/// What a run reads when its commands reach the container through
/// `astra-workspace` in the provider's own shell. It names that route only.
enum DockerWorkspaceRelayPromptGuidance {
    private static let tool = WorkspaceToolCLI.commandName

    static let route = """
    Run every project command inside the container, through your own shell, with `\(tool)`:
    - `\(tool) exec -- 'python -m pytest -q'` runs one short command and answers with its output and exit code. It stops after \(Int(WorkspaceToolCLI.maximumExecSeconds)) seconds.
    - `\(tool) job start --label tests -- 'make test'` starts a longer command, such as a build, a test suite, an install or a migration, and prints its job_id. Follow it with `\(tool) job status <job_id>`, `\(tool) job tail <job_id>` and `\(tool) job wait <job_id>`; stop it with `\(tool) job cancel <job_id>`.
    Quote the whole project command as one argument, on one line, and run each `\(tool)` call on its own, so that pipes, `&&` and redirections happen in the container. It passes no standard input: write longer scripts to a file in the project and run that file. Your own shell runs on the Mac, not in the container. Do not run the project's tools (its Python, Node, compilers, package managers or tests) there: they are different versions, and what they install does not reach the container. ASTRA marks a tool of the container that was run on the Mac. Reading and editing project files with your own tools is fine, because the container has the same files.
    """

    static let pathMapping = "Path mapping: `\(tool)` runs in the container folder that matches the project folder it was called from."

    static let hostContract = """
    Routing contract: you run on host macOS, project commands run in Docker through `\(tool)`, and host services such as GitHub PR metadata, Jira, read-only Google Cloud checks and SSH use ASTRA's `astra-host-control` command when this run has it: `astra-host-control github`, `gcloud`, `ssh` or `jira`. Use `astra-host-control bq` only for bq help/version metadata; BigQuery data access is not available through it. The `Google Cloud commands:` line above says whether `gcloud` and `bq` run in this task's container; when it says they do, run them there, inside `\(tool)`, and not through `astra-host-control`. The browser and Keychain are reached only through ASTRA capabilities named elsewhere in these instructions. Run the `astra-host-control` commands directly, not inside `\(tool)`. Subagents follow the same routes. If a host capability is missing, report it as missing instead of running a host CLI from the container.
    """

    static let connectorAPIGuidance = """
    IMPORTANT: This task's project commands run in a Docker container. Do not use `\(tool)`, curl or raw REST for host connector APIs. When a connector has an `astra-host-control` runtime example, invoke exactly that typed command directly in your shell. BigQuery data access is not available through host-control. The `Google Cloud commands:` line of the Execution Environment section says whether `gcloud` and `bq` run in this task's container; when it says they do, run them there with `\(tool)`, as project commands. WebFetch cannot handle SSO, session cookies, or token-based auth headers.
    """
}
