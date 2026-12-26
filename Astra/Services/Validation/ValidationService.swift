import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

enum ValidationResult {
    case passed(details: String)
    case failed(details: String)
    case error(String)
    /// The check could not be run where it belongs. Not a failed check.
    case notRun(String)
}

struct ValidationCommandResult: Equatable, Sendable {
    let exitCode: Int
    let stdout: String
    let stderr: String
    var launchError: String? = nil
    var timedOut: Bool = false
    var cancelled: Bool = false
    var elapsedTime: TimeInterval = 0
    /// Why the command never ran, when its container could not run it. It says
    /// nothing about the work, so it is not a failed check.
    var couldNotRun: String? = nil
}

protocol ValidationCommandRunning: Sendable {
    /// `additionalWritablePaths`: a multi-path workspace's writable
    /// `additionalPaths` (the same set the agent receives via
    /// `AgentRuntimeProcessRunner.runtimeWritablePaths(for:)`, plus a task
    /// worktree's shared Git directory) — so a validation command that
    /// legitimately writes outside the workspace's primary path (generated
    /// fixtures, build output in another workspace root, Git metadata) isn't
    /// denied by the Seatbelt floor's write jail.
    func run(command: String, workingDirectory: String, environment: [String: String], additionalWritablePaths: [String]) async -> ValidationCommandResult
}

struct ShellValidationCommandRunner: ValidationCommandRunning {
    private let sandboxEnforcementSnapshot: ExecutionSandboxEnforcement?
    private let sandboxSettingsProvider: @Sendable () -> ExecutionSandboxSettings

    init(
        sandboxEnforcementSnapshot: ExecutionSandboxEnforcement? = nil,
        sandboxSettingsProvider: @escaping @Sendable () -> ExecutionSandboxSettings = {
            ExecutionSandboxSettings.current(permissionPolicy: .restricted)
        }
    ) {
        self.sandboxEnforcementSnapshot = sandboxEnforcementSnapshot
        self.sandboxSettingsProvider = sandboxSettingsProvider
    }

    /// `swift build`/`swift test` cannot be reliably wrapped in an OUTER
    /// Seatbelt profile: SwiftPM runs a separate `swift-package` helper that
    /// applies its OWN hardcoded internal Seatbelt profile, and nested
    /// sandboxes can only narrow permissions, never widen them. Confirmed by
    /// direct reproduction — `--disable-sandbox` (SwiftPM's own flag for
    /// exactly this "caller is already sandboxed" scenario) fixes the
    /// manifest-compilation nesting conflict, but a SECOND, distinct internal
    /// restriction remains: `swift-package` hard-blocks `file-write-create`
    /// for any NEW file/directory under `.build` (proved by pre-creating each
    /// denied path one at a time — `repositories`, then `checkouts`, then the
    /// next one — an entire denied operation class, not an enumerable list of
    /// paths that could be pre-seeded). There is no known fix on ASTRA's side.
    /// `xcodebuild` is excluded on the same precautionary basis — it doesn't
    /// execute untrusted manifest code the way SwiftPM does, so it likely
    /// doesn't share this specific mechanism, but this repo has no Xcode
    /// project to verify against, so it is unconfirmed rather than assumed
    /// safe. `make` inherits the exclusion too when its Makefile appears to
    /// delegate to either tool — child processes inherit the parent's
    /// Seatbelt confinement, so a wrapped `make test` that shells out to
    /// `swift test`/`xcodebuild` hits the exact same nested-sandbox conflict.
    /// All three fall through to today's behavior: gated by
    /// `ValidationCommandPolicy` only, no OS-level confinement — this is a
    /// documented limitation, not a silent gap.
    ///
    /// KNOWN RESIDUAL GAP (xcodebuild specifically): unlike `swift`, this
    /// exclusion for `xcodebuild` is a precaution against an UNCONFIRMED
    /// nesting conflict, not a proven one — and excluding it has a real cost:
    /// an Xcode project's Run Script build phases execute arbitrary shell
    /// commands during `xcodebuild build`/`test` (see Apple's build-phase
    /// docs), so an unwrapped `xcodebuild` validation leaves that path
    /// completely unconfined, same as before this floor existed. This is a
    /// real, known limitation — not silently accepted, but not fixed either,
    /// because verifying `xcodebuild` CAN be safely wrapped requires an actual
    /// Xcode project + Seatbelt reproduction this repo (pure SwiftPM) cannot
    /// provide, and shipping an unverified wrap risks the same class of
    /// breakage discovered for `swift`. Revisit if/when a real Xcode-project
    /// test environment is available.
    static func isSelfSandboxingCommand(root: String, makefileMentions: Set<String>) -> Bool {
        if root == "swift" || root == "xcodebuild" { return true }
        if root == "make" { return makefileMentions.contains("swift") || makefileMentions.contains("xcodebuild") }
        return false
    }

    /// Home-relative tool-cache paths for the SPECIFIC tool that was actually
    /// invoked — never a blanket list applied to every command. Granting every
    /// wrapped tool's caches to every command would let e.g. a compromised
    /// `conftest.py` (running under `pytest`) persistently poison npm/yarn/pnpm
    /// state it has no business touching, while the audit still reports the
    /// run as write-confined. `pytest`/`python`/`python3` need none of these
    /// (they get `[]`, the `default` case). For `make`, the underlying tool
    /// isn't visible from the command string alone, so this greps the same
    /// (comment-stripped) Makefile content `isSelfSandboxingCommand` already
    /// read and grants only the caches for package managers it actually
    /// mentions — still a heuristic (false negatives possible for delegation
    /// this scan misses), but far narrower than granting all three
    /// unconditionally.
    ///
    /// `pnpm`'s grant is deliberately `Library/pnpm/store` (the package
    /// store/cache), NOT the whole `Library/pnpm` tree: `pnpm setup` also
    /// installs the pnpm executable itself and other tooling under that home
    /// (confirmed on a real machine — the tree has a `.tools` directory
    /// alongside `store`), so granting the whole tree would let an untrusted
    /// validation script persistently overwrite pnpm's own binary. `yarn`
    /// grants both the classic Yarn 1.x cache (`Library/Caches/Yarn`) and the
    /// modern Yarn 2+ (Berry) global folder default (`.yarn/berry`, per
    /// Yarn's own `enableGlobalCache`/`globalFolder` documentation) since
    /// which major version a workspace uses isn't known ahead of time. `go`
    /// grants the documented macOS default `GOCACHE`
    /// (`Library/Caches/go-build`) and default `GOPATH` module cache
    /// (`go/pkg/mod`) — long-stable, documented Go defaults, but NOT verified
    /// on a real machine (no Go toolchain available where this was written).
    static func toolCacheHomeRelativePaths(forRoot root: String, makefileMentions: Set<String>) -> [String] {
        switch root {
        case "npm":
            return [".npm"]
        case "yarn":
            return ["Library/Caches/Yarn", ".yarn/berry"]
        case "pnpm":
            return ["Library/pnpm/store"]
        case "make":
            var paths: [String] = []
            if makefileMentions.contains("npm") { paths.append(".npm") }
            if makefileMentions.contains("yarn") { paths.append(contentsOf: ["Library/Caches/Yarn", ".yarn/berry"]) }
            if makefileMentions.contains("pnpm") { paths.append("Library/pnpm/store") }
            if makefileMentions.contains("go") { paths.append(contentsOf: ["Library/Caches/go-build", "go/pkg/mod"]) }
            return paths
        default:
            return []
        }
    }

    /// A Makefile larger than this is not scanned at all — `make` is treated
    /// as NOT mentioning any tool, which only ever narrows what gets wrapped/
    /// granted (never widens it; see the callers' fail-toward-more-confinement
    /// framing). The workspace (and therefore its Makefile) is agent/project
    /// controlled, so reading an unbounded file into memory here — including
    /// through a symlink to something large — before validation can even run
    /// would let a workspace force ASTRA to buffer an arbitrarily large
    /// string on every `make` validation. 1 MiB comfortably covers any real
    /// Makefile.
    private static let maxMakefileScanBytes = 1 * 1024 * 1024

    /// Best-effort scan: which of `swift`/`xcodebuild`/`npm`/`yarn`/`pnpm`/`go`
    /// does a Makefile in `workingDirectory` mention? This is NOT a real Make
    /// parser — it does not resolve variables, includes, or conditional logic.
    /// Comments ARE stripped first (Make's `#`-to-end-of-line, honoring `\#`
    /// as an escaped literal `#`) so a workspace can't force an unconfined
    /// `make test` (or force a broader cache grant) merely by adding a
    /// harmless-looking comment mentioning a tool name — the Makefile is
    /// untrusted validation-workspace content. This still isn't a full parser
    /// (an actual unused target/variable name containing the word would still
    /// match), but it closes the specific "add a comment" bypass. A false
    /// positive/negative here only ever moves a `make` command between "wrap
    /// with X caches" and "don't wrap" / "wrap with fewer caches" — never
    /// below today's pre-floor, policy-gated-only baseline.
    static func makefileMentionedTools(workingDirectory: String) -> Set<String> {
        let workspaceRoot = URL(fileURLWithPath: workingDirectory, isDirectory: true)
        let hostFileAccess = HostFileAccessBroker()
        let intent = HostFileAccessIntent.implicitScan(root: workspaceRoot)
        for name in ["Makefile", "makefile", "GNUmakefile"] {
            // Resolve symlinks BEFORE sizing: `URL.resourceValues(.fileSizeKey)`
            // (what `fileSize(at:)` reads) reports a SYMLINK's own size — the
            // length of the path string it stores, typically under 200 bytes —
            // not its target's size. A "Makefile" that's actually a symlink to
            // a multi-GB file would otherwise sail through the size check and
            // still get fully read below. `resolvingSymlinksInPath()` is a
            // path-string/stat-level resolution, not a content read, so it
            // doesn't need its own broker call; using the resolved URL for the
            // read too makes the privacy-boundary check evaluate the REAL
            // target location rather than the symlink's apparent one.
            let url = workspaceRoot.appendingPathComponent(name, isDirectory: false).resolvingSymlinksInPath()
            guard let size = hostFileAccess.fileSize(at: url, intent: intent), size <= maxMakefileScanBytes else { continue }
            guard let contents = try? hostFileAccess.readString(at: url, intent: intent) else { continue }
            let stripped = stripMakefileComments(contents)
            var mentioned: Set<String> = []
            for tool in ["swift", "xcodebuild", "npm", "yarn", "pnpm", "go"] {
                guard let regex = try? NSRegularExpression(pattern: "\\b\(tool)\\b") else { continue }
                let range = NSRange(stripped.startIndex..<stripped.endIndex, in: stripped)
                if regex.firstMatch(in: stripped, range: range) != nil { mentioned.insert(tool) }
            }
            return mentioned
        }
        return []
    }

    /// Strips Make's `#`-to-end-of-line comments from each line, honoring `\#`
    /// as an escaped literal `#` (not a comment start). Not a full Make
    /// tokenizer — just enough to keep an obvious comment from being read as
    /// a real tool invocation.
    static func stripMakefileComments(_ contents: String) -> String {
        contents.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
            var previousWasBackslash = false
            for index in line.indices {
                let character = line[index]
                if character == "#", !previousWasBackslash {
                    return line[line.startIndex..<index]
                }
                previousWasBackslash = character == "\\"
            }
            return line
        }.joined(separator: "\n")
    }

    func run(command: String, workingDirectory: String, environment: [String: String], additionalWritablePaths: [String]) async -> ValidationCommandResult {
        // `rootToken` should always resolve here: ValidationCommandPolicy
        // already parsed and allowed this exact command upstream (`runTests`/
        // `evaluateCommand`'s guard clauses). Fail toward MORE confinement
        // (wrap, no extra tool caches) rather than treat an unparseable
        // command as safe to exclude from wrapping.
        let root = ValidationCommandPolicy.rootToken(of: command) ?? ""
        let makefileMentions = root == "make" ? Self.makefileMentionedTools(workingDirectory: workingDirectory) : []

        guard !Self.isSelfSandboxingCommand(root: root, makefileMentions: makefileMentions) else {
            AppLogger.audit(.sandboxSkipped, category: "Validation", fields: [
                "reason": "self_sandboxing_toolchain"
            ], level: .debug)
            return await runShell(executablePath: "/bin/zsh", arguments: ["-c", command], environment: environment, workingDirectory: workingDirectory)
        }

        // Queue admission owns this decision for the whole run. Applying its
        // snapshot prevents a concurrent Settings change from introducing or
        // removing confinement between provider execution and validation.
        let settings = sandboxSettingsProvider()
            .applyingAdmissionSnapshot(
                sandboxEnforcementSnapshot,
                permissionPolicy: .restricted
            )
        let decision = ExecutionSandbox.decideForCommand(
            executablePath: "/bin/zsh",
            arguments: ["-c", command],
            currentDirectory: workingDirectory,
            environment: environment,
            additionalWritablePaths: additionalWritablePaths,
            homeWritableRelativePaths: Self.toolCacheHomeRelativePaths(forRoot: root, makefileMentions: makefileMentions),
            settings: settings
        )

        switch decision {
        case .applied(let executablePath, let arguments, let writableRoots):
            AppLogger.audit(.sandboxApplied, category: "Validation", fields: [
                "writable_root_count": String(writableRoots.count)
            ], level: .debug)
            return await runShell(executablePath: executablePath, arguments: arguments, environment: environment, workingDirectory: workingDirectory)
        case .skipped(let reason):
            AppLogger.audit(.sandboxSkipped, category: "Validation", fields: ["reason": reason], level: .debug)
            return await runShell(executablePath: "/bin/zsh", arguments: ["-c", command], environment: environment, workingDirectory: workingDirectory)
        case .fallback(let reason):
            AppLogger.audit(.sandboxFallback, category: "Validation", fields: ["reason": reason], level: .warning)
            return await runShell(executablePath: "/bin/zsh", arguments: ["-c", command], environment: environment, workingDirectory: workingDirectory)
        case .failClosed(let reason):
            let message = "ASTRA could not apply the execution sandbox required for validation confinement (\(reason)); the run was blocked."
            AppLogger.audit(.sandboxFailed, category: "Validation", fields: ["reason": reason], level: .error)
            return ValidationCommandResult(exitCode: -1, stdout: "", stderr: message, launchError: message)
        }
    }

    private func runShell(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String
    ) async -> ValidationCommandResult {
        await RuntimeValidationCommandRunner.run(path: executablePath, arguments: arguments,
            environment: environment, directory: workingDirectory, timeout: 300)
    }


}

struct TaskValidationContractEvaluation: Sendable, Equatable {
    var didRun: Bool
    var outcome: TaskValidationContractOutcome
    var canComplete: Bool
    var summary: String
    var failedRequiredAssertionIDs: [String]
    /// Nothing failed: what is missing is only what could not be run.
    var couldNotBeChecked = false

    static let notRequired = TaskValidationContractEvaluation(
        didRun: false,
        outcome: .notRequired,
        canComplete: true,
        summary: "No validation contract required.",
        failedRequiredAssertionIDs: []
    )
}

struct ValidationAssertionExecutionResult: Sendable, Equatable {
    var outcome: TaskValidationAssertionOutcome
    var payload: TaskValidationAssertionEventPayload

    init(payload: TaskValidationAssertionEventPayload) {
        self.payload = payload
        self.outcome = payload.outcome
    }

    var status: TaskValidationAssertionOutcome {
        outcome
    }

    var didPass: Bool {
        outcome.didPass
    }

    var auditFields: [String: String] {
        [
            "result": outcome.rawValue,
            "plan_id": payload.planID.uuidString,
            "assertion_id": payload.assertionID,
            "assertion_method": payload.method.rawValue,
            "assertion_scope": payload.scope.rawValue,
            "required": String(payload.required),
            "exit_code": payload.exitCode.map(String.init) ?? "none",
            "path": payload.path ?? "none",
            "failure_reason": payload.reason ?? "none"
        ]
    }
}

enum ValidationService {
    private static let maximumTextContainsBytes: UInt64 = 2 * 1024 * 1024
    static var textContainsFileSizeProbe: (String) -> UInt64? = defaultFileSize

    private static func validationCommandEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"] ?? "") + ":\(RuntimePathResolver.shellPathSuffix)"
        return env
    }

    static let containerUnavailableReason = "container_unavailable"

    /// Stops a run whose required checks could not be run. It is not accepted,
    /// but nothing says that its work is wrong either.
    static let notCheckedStopReason: TaskRunStopReason = .validationNotRun

    static func notCheckedMessage(_ reason: String) -> String {
        "The result could not be checked, so it needs your review. \(reason)"
    }

    static let unverifiableWorktreeMessage =
        "This task's worktree is missing, replaced, or no longer verifiable, so the validation command didn't run."

    /// Whether the task's worktree binding still verifies. It is checked
    /// again right before every validation command, since the worktree can
    /// be replaced after the run launched while its pin stays in place.
    static func worktreeIsVerifiable(for task: AgentTask) -> Bool {
        if case .invalid = TaskWorktreeBinding.state(of: task) { return false }
        return true
    }

    /// An absolute path in a check must be in the project's folder: on this Mac
    /// or, for a check that runs in a container, where that folder is in there.
    /// Where that is not known the command does not run, and `runCommand` says so.
    private static func isAllowed(
        _ command: String,
        workingDirectory: String,
        place: WorkspaceContainerValidationRunner.Place,
        by policy: (String, String?) -> Bool
    ) -> Bool {
        if policy(command, workingDirectory) { return true }
        switch place {
        case .thisMac: return false
        case .unreadable: return true
        case .container(let environment):
            let mapper = ExecutionEnvironmentPathMapper(mounts: environment.mounts)
            guard let folder = mapper.containerPath(forHostPath: workingDirectory) else { return true }
            // The folder can be in there twice: a worktree with submodules is at
            // its path on this Mac and at the one the project's definition names.
            let others = environment.mounts
                .compactMap { ExecutionEnvironmentPathMapper(mounts: [$0]).containerPath(forHostPath: workingDirectory) }
                .filter { mapper.hostPath(forContainerPath: $0) == WorkspacePathPresentation.standardizedPath(workingDirectory) }
            return ([folder] + others).contains { policy(command, $0) }
        }
    }

    /// The only place a validation command starts. A task whose commands run
    /// in a container has its checks run there and never on this Mac, whichever
    /// `commandRunner` the caller brought.
    private static func runCommand(
        _ command: String,
        workingDirectory: String,
        task: AgentTask,
        place: WorkspaceContainerValidationRunner.Place,
        commandRunner: ValidationCommandRunning,
        containerRunner: WorkspaceContainerValidationRunner
    ) async -> ValidationCommandResult {
        switch place {
        case .container(let environment):
            guard worktreeIsVerifiable(for: task) else {
                return WorkspaceContainerValidationRunner.notRun("This task's worktree is missing, replaced, or no longer verifiable.")
            }
            return await containerRunner.run(
                command: command, workingDirectory: workingDirectory, environment: environment, taskID: task.id
            )
        case .unreadable:
            return WorkspaceContainerValidationRunner.notRun("ASTRA could not read where this run worked.")
        case .thisMac:
            return await commandRunner.run(
                command: command,
                workingDirectory: workingDirectory,
                environment: validationCommandEnvironment(),
                additionalWritablePaths: AgentRuntimeProcessRunner.confinedCommandWritablePaths(for: task)
            )
        }
    }

    /// Run tests in the task's workspace using the configured test command.
    /// `run` is the run being checked, which records where its commands ran.
    static func runTests(
        task: AgentTask,
        run: TaskRun? = nil,
        commandRunner: ValidationCommandRunning = ShellValidationCommandRunner(),
        containerRunner: WorkspaceContainerValidationRunner = .init()
    ) async -> ValidationResult {
        let command = task.testCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else {
            return .error("No test command configured")
        }
        let workingDirectory = TaskWorkspaceAccess(task: task).codeWorkingDirectory
        let place = await WorkspaceContainerValidationRunner.place(task: task, run: run)
        guard isAllowed(command, workingDirectory: workingDirectory, place: place,
                        by: ValidationCommandPolicy.isRunTestsCommandAllowed) else {
            AppLogger.audit(.validationFailed, category: "Validation", taskID: task.id, fields: [
                "reason": "command_not_allowed",
                "command_length": String(command.count),
                "workspace_id": task.workspace?.id.uuidString ?? "none"
            ], level: .error)
            return .error("Validation test command is not allowed. Use a standard test or build command.")
        }

        AppLogger.audit(.validationStarted, category: "Validation", taskID: task.id, fields: [
            "command_length": String(command.count),
            "workspace_id": task.workspace?.id.uuidString ?? "none"
        ])
        guard place != .thisMac || worktreeIsVerifiable(for: task) else {
            AppLogger.audit(.validationFailed, category: "Validation", taskID: task.id, fields: [
                "reason": "worktree_unverifiable"
            ], level: .error)
            return .error(unverifiableWorktreeMessage)
        }

        let result = await runCommand(
            command, workingDirectory: workingDirectory, task: task, place: place,
            commandRunner: commandRunner, containerRunner: containerRunner
        )
        if let reason = result.couldNotRun {
            AppLogger.audit(.validationFailed, category: "Validation", taskID: task.id, fields: [
                "reason": containerUnavailableReason
            ], level: .error)
            return .notRun(reason)
        }
        let output = [result.stdout, result.stderr].filter { !$0.isEmpty }.joined(separator: "\n")

        if result.exitCode == 0 {
            AppLogger.audit(.validationPassed, category: "Validation", taskID: task.id, fields: [
                "exit_code": String(result.exitCode)
            ])
            return .passed(details: output.isEmpty ? "All tests passed" : String(output.suffix(500)))
        } else {
            AppLogger.audit(.validationFailed, category: "Validation", taskID: task.id, fields: [
                "exit_code": String(result.exitCode)
            ], level: .error)
            return .failed(details: String(output.suffix(1000)))
        }
    }

    /// AI self-check: ask the configured utility runtime to review the changes for correctness.
    static func aiCheck(
        task: AgentTask,
        claudePath: String,
        model: String = "claude-haiku-4-5-20251001",
        utilityRuntime: AgentUtilityRuntimeConfiguration? = nil,
        workspacePath: String? = nil
    ) async -> ValidationResult {
        var utilityRuntime = utilityRuntime ?? .claude(path: claudePath, model: model, project: .of(task))
        utilityRuntime.project = .of(task)
        guard let latestRun = task.runs.sorted(by: { $0.startedAt > $1.startedAt }).first else {
            return .error("No run to validate")
        }

        let changes = latestRun.fileChanges
        guard !changes.isEmpty else {
            return .error("No file changes to review")
        }

        var changeSummary = ""
        for change in changes.prefix(10) {
            changeSummary += "[\(change.changeType)] \(change.path)\n"
            if change.kind == .edit {
                if let old = change.oldString { changeSummary += "- \(old.prefix(200))\n" }
                if let new = change.newString { changeSummary += "+ \(new.prefix(200))\n" }
            }
        }

        let prompt = """
        Review the agent's work for correctness. The task goal was: "\(task.goal)"

        Changes made:
        \(changeSummary)

        Agent's output: \(latestRun.output.prefix(500))

        Reply with ONLY "PASS" or "FAIL" on the first line, followed by a brief explanation.
        """

        AppLogger.audit(.validationStarted, category: "Validation", taskID: task.id, fields: [
            "mode": "ai_self_check",
            "changes_count": String(changes.count)
        ])

        let result = await AgentUtilityRuntimeRunner.runPrompt(
            prompt,
            workspacePath: workspacePath ?? TaskWorkspaceAccess(task: task).codeWorkingDirectory,
            configuration: utilityRuntime,
            project: .read
        )
        guard result.exitCode == 0 else {
            return .error("AI check provider failed: \(String(result.error.prefix(300)))")
        }
        let trimmed = result.output

        if trimmed.uppercased().hasPrefix("PASS") {
            AppLogger.audit(.validationPassed, category: "Validation", taskID: task.id, fields: [
                "mode": "ai_self_check"
            ])
            return .passed(details: trimmed)
        } else if trimmed.uppercased().hasPrefix("FAIL") {
            AppLogger.audit(.validationFailed, category: "Validation", taskID: task.id, fields: [
                "mode": "ai_self_check"
            ], level: .warning)
            return .failed(details: trimmed)
        } else {
            return .passed(details: "AI response: \(String(trimmed.prefix(300)))")
        }
    }

    @MainActor
    static func runContract(
        task: AgentTask,
        plan: TaskPlanPayload,
        run: TaskRun?,
        modelContext: ModelContext,
        workspacePath: String? = nil,
        verifierRuntime: AgentUtilityRuntimeConfiguration? = nil,
        commandRunner: ValidationCommandRunning = ShellValidationCommandRunner(),
        containerRunner: WorkspaceContainerValidationRunner = .init()
    ) async -> TaskValidationContractEvaluation {
        guard let contract = plan.validationContract, !contract.assertions.isEmpty else {
            return .notRequired
        }

        AppLogger.audit(.validationStarted, category: "Validation", taskID: task.id, fields: [
            "mode": "validation_contract",
            "plan_id": plan.planID.uuidString,
            "assertion_count": String(contract.assertions.count),
            "run_id": run?.id.uuidString ?? "none"
        ])

        var finalPayloads: [TaskValidationAssertionEventPayload] = []
        finalPayloads.reserveCapacity(contract.assertions.count)

        for assertion in contract.assertions {
            guard !Task.isCancelled, RuntimeSettlementExecutionScope.current?.isCancelled != true else {
                return .init(didRun: true, outcome: .failed, canComplete: false,
                    summary: "Validation cancelled.", failedRequiredAssertionIDs: [])
            }
            recordAssertionEvent(
                type: TaskValidationEventTypes.assertionStarted,
                planID: plan.planID,
                assertion: assertion,
                status: "started",
                summary: "Started validation assertion: \(assertion.description)",
                task: task,
                run: run,
                modelContext: modelContext
            )

            let assertionResult = await evaluate(
                assertion: assertion,
                plan: plan,
                task: task,
                run: run,
                modelContext: modelContext,
                workspacePath: workspacePath ?? TaskWorkspaceAccess(task: task).codeWorkingDirectory,
                verifierRuntime: verifierRuntime,
                commandRunner: commandRunner,
                containerRunner: containerRunner
            )
            guard !Task.isCancelled, RuntimeSettlementExecutionScope.current?.isCancelled != true else {
                return .init(didRun: true, outcome: .failed, canComplete: false,
                    summary: "Validation cancelled.", failedRequiredAssertionIDs: [])
            }
            let payload = assertionResult.payload
            finalPayloads.append(payload)
            let eventType = switch payload.status {
            case "passed": TaskValidationEventTypes.assertionPassed
            case "skipped": TaskValidationEventTypes.assertionSkipped
            default: TaskValidationEventTypes.assertionFailed
            }
            modelContext.insert(TaskEvent.structuredPayloadEvent(
                task: task,
                type: eventType,
                payload: payload,
                run: run
            ))

            let auditEvent = switch payload.status {
            case "passed": AuditEvent.validationAssertionPassed
            case "skipped": AuditEvent.validationAssertionSkipped
            default: AuditEvent.validationAssertionFailed
            }
            var fields = assertionResult.auditFields
            fields["run_id"] = run?.id.uuidString ?? "none"
            AppLogger.audit(
                auditEvent,
                category: "Validation",
                taskID: task.id,
                fields: fields,
                level: payload.status != "passed" && assertion.required ? .warning : .info
            )
        }

        let requiredResults = finalPayloads.filter(\.required)
        let failedRequired = requiredResults.filter { $0.status != "passed" }
        let requiredPassed = requiredResults.count - failedRequired.count
        let canComplete = failedRequired.isEmpty
        // A check that did not run says nothing about the work, so it is not
        // counted as a failure and asks for no correction.
        let notRun = failedRequired.filter { $0.reason == containerUnavailableReason }
        let failed = failedRequired.filter { $0.reason != containerUnavailableReason }
        let couldNotBeChecked = failed.isEmpty && !notRun.isEmpty
        let whyNotRun = notRun.first?.summary ?? ""
        let summary = if canComplete {
            "Validation contract passed: \(requiredPassed)/\(requiredResults.count) required assertions passed."
        } else if couldNotBeChecked {
            notCheckedMessage(whyNotRun)
        } else {
            "Validation contract failed: \(failed.count) required assertion\(failed.count == 1 ? "" : "s") did not pass."
                + (notRun.isEmpty ? "" : " \(notRun.count) more could not be checked. \(whyNotRun)")
        }

        let contractPayload = TaskValidationContractEventPayload(
            version: 1,
            planID: plan.planID,
            status: canComplete ? TaskValidationContractOutcome.passed.rawValue : TaskValidationContractOutcome.failed.rawValue,
            requiredPassed: requiredPassed,
            requiredTotal: requiredResults.count,
            failedRequiredAssertionIDs: failedRequired.map(\.assertionID),
            summary: summary
        )
        let contractEventType = canComplete
            ? TaskValidationEventTypes.contractPassed
            : TaskValidationEventTypes.contractFailed
        modelContext.insert(TaskEvent.structuredPayloadEvent(
            task: task,
            type: contractEventType,
            payload: contractPayload,
            run: run
        ))
        if !canComplete {
            recordCorrectiveSteps(
                failedAssertions: failed,
                planID: plan.planID,
                task: task,
                run: run,
                modelContext: modelContext
            )
        }
        AppLogger.audit(
            canComplete ? .validationContractPassed : .validationContractFailed,
            category: "Validation",
            taskID: task.id,
            fields: [
                "plan_id": plan.planID.uuidString,
                "run_id": run?.id.uuidString ?? "none",
                "required_passed": String(requiredPassed),
                "required_total": String(requiredResults.count),
                "failed_required": failed.map(\.assertionID).joined(separator: ","),
                "not_run_required": notRun.map(\.assertionID).joined(separator: ",")
            ],
            level: canComplete ? .info : .warning
        )
        TaskContextStateManager.refresh(task: task)

        return TaskValidationContractEvaluation(
            didRun: true,
            outcome: contractPayload.outcome,
            canComplete: canComplete,
            summary: summary,
            failedRequiredAssertionIDs: failedRequired.map(\.assertionID),
            couldNotBeChecked: couldNotBeChecked
        )
    }

    @MainActor
    private static func recordCorrectiveSteps(
        failedAssertions: [TaskValidationAssertionEventPayload],
        planID: UUID,
        task: AgentTask,
        run: TaskRun?,
        modelContext: ModelContext
    ) {
        for failure in failedAssertions {
            TaskCorrectiveWorkService.recordProposedStep(
                planID: planID,
                sourceRunID: run?.id,
                failedAssertionID: failure.assertionID,
                failureSummary: failure.summary,
                suggestedRepair: suggestedRepair(for: failure),
                task: task,
                run: run,
                modelContext: modelContext
            )
        }
    }

    private static func suggestedRepair(for failure: TaskValidationAssertionEventPayload) -> String {
        switch failure.method {
        case .command:
            if failure.reason == "command_not_allowed" {
                return "Replace this command assertion with structured artifact, text_contains, browser_behavior, or verifier assertions; do not use shell composition."
            }
            let command = failure.command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return command.isEmpty
                ? "Add or fix the missing validation command, then rerun validation."
                : "Fix the work until this command exits 0: \(command)"
        case .artifact:
            let path = failure.path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return path.isEmpty
                ? "Specify and create the required artifact, then rerun validation."
                : "Create or update the required artifact at \(path), then rerun validation."
        case .manual:
            return "Request the required manual review or change the contract if this proof is no longer required."
        case .textEvidence:
            return "Record structured validation evidence for this assertion, then rerun validation."
        case .textContains:
            let path = failure.path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return path.isEmpty
                ? "Add the expected text to the required artifact, then rerun validation."
                : "Update \(path) so it contains the expected text, then rerun validation."
        case .verifier:
            return "Address the verifier finding, then rerun the independent verifier assertion."
        case .browserBehavior:
            return "Fix the browser-visible behavior or update the expected evidence, then rerun validation."
        }
    }

    @MainActor
    private static func recordAssertionEvent(
        type: String,
        planID: UUID,
        assertion: TaskValidationAssertion,
        status: String,
        summary: String,
        task: AgentTask,
        run: TaskRun?,
        modelContext: ModelContext
    ) {
        let payload = TaskValidationAssertionEventPayload(
            version: 1,
            planID: planID,
            assertionID: assertion.id,
            scope: assertion.scope,
            stepID: assertion.stepID,
            method: assertion.method,
            required: assertion.required,
            status: status,
            summary: summary,
            command: assertion.command,
            exitCode: nil,
            path: assertion.path,
            evidence: nil,
            reason: nil
        )
        modelContext.insert(TaskEvent.structuredPayloadEvent(
            task: task,
            type: type,
            payload: payload,
            run: run
        ))
        AppLogger.audit(.validationAssertionStarted, category: "Validation", taskID: task.id, fields: [
            "plan_id": planID.uuidString,
            "assertion_id": assertion.id,
            "assertion_method": assertion.method.rawValue,
            "required": String(assertion.required)
        ])
    }

    @MainActor
    private static func evaluate(
        assertion: TaskValidationAssertion,
        plan: TaskPlanPayload,
        task: AgentTask,
        run: TaskRun?,
        modelContext: ModelContext,
        workspacePath: String,
        verifierRuntime: AgentUtilityRuntimeConfiguration?,
        commandRunner: ValidationCommandRunning,
        containerRunner: WorkspaceContainerValidationRunner
    ) async -> ValidationAssertionExecutionResult {
        let payload: TaskValidationAssertionEventPayload
        switch assertion.method {
        case .command:
            payload = await evaluateCommand(
                assertion: assertion,
                planID: plan.planID,
                task: task,
                run: run,
                workspacePath: workspacePath,
                commandRunner: commandRunner,
                containerRunner: containerRunner
            )
        case .artifact:
            payload = evaluateArtifact(
                assertion: assertion,
                planID: plan.planID,
                task: task,
                workspacePath: workspacePath
            )
        case .manual:
            payload = evaluateManual(assertion: assertion, planID: plan.planID, task: task)
        case .textEvidence:
            payload = evaluateTextEvidence(assertion: assertion, planID: plan.planID, task: task, run: run)
        case .textContains:
            payload = evaluateTextContains(
                assertion: assertion,
                planID: plan.planID,
                task: task,
                workspacePath: workspacePath
            )
        case .verifier:
            payload = await evaluateVerifier(
                assertion: assertion,
                plan: plan,
                task: task,
                run: run,
                modelContext: modelContext,
                workspacePath: workspacePath,
                verifierRuntime: verifierRuntime
            )
        case .browserBehavior:
            payload = evaluateBrowserBehavior(
                assertion: assertion,
                planID: plan.planID,
                task: task,
                run: run,
                modelContext: modelContext,
                workspacePath: workspacePath
            )
        }
        return ValidationAssertionExecutionResult(payload: payload)
    }

    private static func evaluateCommand(
        assertion: TaskValidationAssertion,
        planID: UUID,
        task: AgentTask,
        run: TaskRun?,
        workspacePath: String,
        commandRunner: ValidationCommandRunning,
        containerRunner: WorkspaceContainerValidationRunner
    ) async -> TaskValidationAssertionEventPayload {
        guard let command = assertion.command?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty else {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "failed",
                summary: "Command assertion is missing a command.",
                command: assertion.command,
                reason: "missing_command"
            )
        }
        let place = await WorkspaceContainerValidationRunner.place(task: task, run: run)
        guard isAllowed(command, workingDirectory: workspacePath, place: place,
                        by: ValidationCommandPolicy.isAssertionCommandAllowed) else {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "failed",
                summary: "Command assertion is outside ASTRA's validation command allowlist.",
                command: command,
                reason: "command_not_allowed"
            )
        }
        guard place != .thisMac || worktreeIsVerifiable(for: task) else {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "failed",
                summary: unverifiableWorktreeMessage,
                command: command,
                reason: "worktree_unverifiable"
            )
        }

        let result = await runCommand(
            command, workingDirectory: workspacePath, task: task, place: place,
            commandRunner: commandRunner, containerRunner: containerRunner
        )
        if let reason = result.couldNotRun {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "skipped",
                summary: reason,
                command: command,
                reason: containerUnavailableReason
            )
        }
        let output = [result.stdout, result.stderr]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = result.exitCode == 0
            ? "Command passed."
            : "Command failed with exit code \(result.exitCode)."

        return assertionPayload(
            assertion: assertion,
            planID: planID,
            status: result.exitCode == 0 ? "passed" : "failed",
            summary: output.isEmpty ? summary : "\(summary) \(String(output.prefix(500)))",
            command: command,
            exitCode: result.exitCode,
            evidence: output.isEmpty ? nil : String(output.prefix(1000)),
            reason: result.exitCode == 0 ? nil : "command_failed"
        )
    }

    private static func evaluateArtifact(
        assertion: TaskValidationAssertion,
        planID: UUID,
        task: AgentTask,
        workspacePath: String
    ) -> TaskValidationAssertionEventPayload {
        guard let requestedPath = assertion.path?.trimmingCharacters(in: .whitespacesAndNewlines), !requestedPath.isEmpty else {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "failed",
                summary: "Artifact assertion is missing a path.",
                path: assertion.path,
                reason: "missing_path"
            )
        }
        guard isScopedValidationArtifactPath(requestedPath) else {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "failed",
                summary: "Artifact assertion path must be relative to the task folder or workspace.",
                path: requestedPath,
                reason: "path_outside_scope"
            )
        }

        let scopedCandidate = scopedExistingArtifactPath(
            requestedPath,
            task: task,
            workspacePath: workspacePath,
            allowDirectory: artifactAssertionAllowsDirectory(assertion)
        )
        let existingPath = scopedCandidate.path
        if let existingPath {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "passed",
                summary: "Artifact exists at \(existingPath).",
                path: existingPath,
                evidence: existingPath
            )
        }
        if scopedCandidate.rejectedOutOfScope {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "failed",
                summary: "Artifact assertion resolved outside the task folder or workspace.",
                path: requestedPath,
                reason: "path_outside_scope"
            )
        }
        if scopedCandidate.rejectedDirectory {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "failed",
                summary: "Artifact assertion matched a directory, but this contract requires a file artifact.",
                path: requestedPath,
                reason: "artifact_directory_not_allowed"
            )
        }

        return assertionPayload(
            assertion: assertion,
            planID: planID,
            status: "failed",
            summary: "Artifact was not found. Checked: \(scopedCandidate.checked.joined(separator: ", ")).",
            path: requestedPath,
            reason: "artifact_missing"
        )
    }

    private static func evaluateManual(
        assertion: TaskValidationAssertion,
        planID: UUID,
        task: AgentTask
    ) -> TaskValidationAssertionEventPayload {
        if let event = latestPassingAssertionEvent(task: task, planID: planID, assertionID: assertion.id) {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "passed",
                summary: "Manual approval was already recorded.",
                evidence: event.id.uuidString
            )
        }
        return assertionPayload(
            assertion: assertion,
            planID: planID,
            status: assertion.required ? "failed" : "skipped",
            summary: assertion.required ? "Manual review is required before completion." : "Manual review was not required.",
            reason: assertion.required ? "manual_review_required" : "manual_review_optional"
        )
    }

    private static func evaluateTextEvidence(
        assertion: TaskValidationAssertion,
        planID: UUID,
        task: AgentTask,
        run: TaskRun?
    ) -> TaskValidationAssertionEventPayload {
        let query = firstNonEmpty(assertion.evidenceQuery, assertion.description)
        let evidenceEvents = task.events.filter { event in
            event.type == TaskValidationEventTypes.evidence &&
                (event.payload.localizedCaseInsensitiveContains(assertion.id) ||
                 (!query.isEmpty && event.payload.localizedCaseInsensitiveContains(query)))
        }
        if let event = evidenceEvents.sorted(by: { $0.timestamp > $1.timestamp }).first {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "passed",
                summary: "Structured text evidence was recorded.",
                evidence: event.id.uuidString
            )
        }

        if let run, run.output.localizedCaseInsensitiveContains("VALIDATION_EVIDENCE \(assertion.id)") {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "passed",
                summary: "Run output included a validation evidence marker.",
                evidence: run.id.uuidString
            )
        }

        return assertionPayload(
            assertion: assertion,
            planID: planID,
            status: assertion.required ? "failed" : "skipped",
            summary: assertion.required ? "No structured text evidence was recorded." : "Optional text evidence was not recorded.",
            reason: assertion.required ? "text_evidence_missing" : "text_evidence_optional"
        )
    }

    private static func evaluateTextContains(
        assertion: TaskValidationAssertion,
        planID: UUID,
        task: AgentTask,
        workspacePath: String
    ) -> TaskValidationAssertionEventPayload {
        guard let requestedPath = assertion.path?.trimmingCharacters(in: .whitespacesAndNewlines), !requestedPath.isEmpty else {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "failed",
                summary: "Text contains assertion is missing an artifact path.",
                path: assertion.path,
                reason: "missing_path"
            )
        }
        guard isScopedValidationArtifactPath(requestedPath) else {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "failed",
                summary: "Text contains assertion path must be relative to the task folder or workspace.",
                path: requestedPath,
                reason: "path_outside_scope"
            )
        }

        let expected = assertion.evidenceQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !expected.isEmpty else {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "failed",
                summary: "Text contains assertion is missing expected text.",
                path: requestedPath,
                reason: "missing_expected_text"
            )
        }

        let scopedCandidate = scopedExistingArtifactPath(
            requestedPath,
            task: task,
            workspacePath: workspacePath,
            allowDirectory: false
        )
        guard let existingPath = scopedCandidate.path else {
            let reason: String
            let summary: String
            if scopedCandidate.rejectedOutOfScope {
                reason = "path_outside_scope"
                summary = "Text contains artifact resolved outside the task folder or workspace."
            } else if scopedCandidate.rejectedDirectory {
                reason = "artifact_directory_not_allowed"
                summary = "Text contains assertion matched a directory, but text validation requires a file artifact."
            } else {
                reason = "artifact_missing"
                summary = "Text contains artifact was not found. Checked: \(scopedCandidate.checked.joined(separator: ", "))."
            }
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "failed",
                summary: summary,
                path: requestedPath,
                reason: reason
            )
        }

        guard let byteCount = textContainsFileSizeProbe(existingPath) else {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "failed",
                summary: "Text contains artifact size could not be determined safely.",
                path: existingPath,
                reason: "artifact_size_unknown"
            )
        }

        if byteCount > maximumTextContainsBytes {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "failed",
                summary: "Text contains artifact is too large to inspect safely.",
                path: existingPath,
                reason: "artifact_too_large"
            )
        }

        guard let content = readScopedArtifactText(
            at: existingPath,
            task: task,
            workspacePath: workspacePath
        ) else {
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: "failed",
                summary: "Text contains artifact could not be read as UTF-8 text.",
                path: existingPath,
                reason: "artifact_text_unreadable"
            )
        }

        let matched = content.localizedCaseInsensitiveContains(expected)
        let summary = matched
            ? "Artifact text contains expected text in \(existingPath)."
            : "Artifact text did not contain expected text: \(String(expected.prefix(160)))."
        return assertionPayload(
            assertion: assertion,
            planID: planID,
            status: matched ? "passed" : (assertion.required ? "failed" : "skipped"),
            summary: summary,
            path: existingPath,
            evidence: matched ? String(expected.prefix(500)) : nil,
            reason: matched ? nil : "expected_text_missing"
        )
    }

    @MainActor
    private static func evaluateBrowserBehavior(
        assertion: TaskValidationAssertion,
        planID: UUID,
        task: AgentTask,
        run: TaskRun?,
        modelContext: ModelContext,
        workspacePath: String
    ) -> TaskValidationAssertionEventPayload {
        recordBehaviorEvent(
            type: TaskValidationBehaviorEventTypes.started,
            auditEvent: .validationBehaviorStarted,
            planID: planID,
            assertionID: assertion.id,
            path: assertion.path,
            summary: "Started browser behavior validation.",
            task: task,
            run: run,
            modelContext: modelContext
        )

        guard let requestedPath = assertion.path?.trimmingCharacters(in: .whitespacesAndNewlines), !requestedPath.isEmpty else {
            let summary = "Browser behavior assertion is missing an artifact path."
            recordBehaviorEvent(
                type: TaskValidationBehaviorEventTypes.failed,
                auditEvent: .validationBehaviorFailed,
                planID: planID,
                assertionID: assertion.id,
                path: assertion.path,
                summary: summary,
                reason: "missing_path",
                task: task,
                run: run,
                modelContext: modelContext
            )
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: assertion.required ? "failed" : "skipped",
                summary: summary,
                reason: "missing_path"
            )
        }
        guard isScopedValidationArtifactPath(requestedPath) else {
            let summary = "Browser behavior artifact path must be relative to the task folder or workspace."
            recordBehaviorEvent(
                type: TaskValidationBehaviorEventTypes.failed,
                auditEvent: .validationBehaviorFailed,
                planID: planID,
                assertionID: assertion.id,
                path: requestedPath,
                summary: summary,
                reason: "path_outside_scope",
                task: task,
                run: run,
                modelContext: modelContext
            )
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: assertion.required ? "failed" : "skipped",
                summary: summary,
                path: requestedPath,
                reason: "path_outside_scope"
            )
        }

        let scopedCandidate = scopedExistingArtifactPath(
            requestedPath,
            task: task,
            workspacePath: workspacePath,
            allowDirectory: false
        )
        guard let existingPath = scopedCandidate.path else {
            let reason: String
            let summary: String
            if scopedCandidate.rejectedOutOfScope {
                reason = "path_outside_scope"
                summary = "Browser behavior artifact resolved outside the task folder or workspace."
            } else if scopedCandidate.rejectedDirectory {
                reason = "artifact_directory_not_allowed"
                summary = "Browser behavior artifact matched a directory, but browser behavior validation requires a file artifact."
            } else {
                reason = "artifact_missing"
                summary = "Browser behavior artifact was not found. Checked: \(scopedCandidate.checked.joined(separator: ", "))."
            }
            recordBehaviorEvent(
                type: TaskValidationBehaviorEventTypes.failed,
                auditEvent: .validationBehaviorFailed,
                planID: planID,
                assertionID: assertion.id,
                path: requestedPath,
                summary: summary,
                reason: reason,
                task: task,
                run: run,
                modelContext: modelContext
            )
            return assertionPayload(
                assertion: assertion,
                planID: planID,
                status: assertion.required ? "failed" : "skipped",
                summary: summary,
                path: requestedPath,
                reason: reason
            )
        }

        let content = readScopedArtifactText(
            at: existingPath,
            task: task,
            workspacePath: workspacePath
        ) ?? ""
        let renderedSummary = renderedTextSummary(from: content)
        let expected = firstNonEmpty(assertion.evidenceQuery, assertion.description)
        let matched = expected.isEmpty || renderedSummary.localizedCaseInsensitiveContains(expected)
        let evidencePath = writeBehaviorEvidence(
            assertionID: assertion.id,
            planID: planID,
            sourcePath: existingPath,
            expected: expected,
            matched: matched,
            renderedSummary: renderedSummary,
            task: task,
            workspacePath: workspacePath
        )
        if let evidencePath {
            recordBehaviorEvent(
                type: TaskValidationBehaviorEventTypes.evidenceAttached,
                auditEvent: .validationBehaviorEvidenceAttached,
                planID: planID,
                assertionID: assertion.id,
                path: existingPath,
                evidencePath: evidencePath,
                summary: "Attached browser behavior evidence.",
                task: task,
                run: run,
                modelContext: modelContext
            )
        }

        let summary = matched
            ? "Browser behavior evidence matched expected text in \(existingPath)."
            : "Browser behavior evidence did not contain expected text: \(expected)."
        recordBehaviorEvent(
            type: matched ? TaskValidationBehaviorEventTypes.passed : TaskValidationBehaviorEventTypes.failed,
            auditEvent: matched ? .validationBehaviorPassed : .validationBehaviorFailed,
            planID: planID,
            assertionID: assertion.id,
            path: existingPath,
            evidencePath: evidencePath,
            summary: summary,
            reason: matched ? nil : "expected_text_missing",
            task: task,
            run: run,
            modelContext: modelContext
        )

        return assertionPayload(
            assertion: assertion,
            planID: planID,
            status: matched ? "passed" : (assertion.required ? "failed" : "skipped"),
            summary: summary,
            path: existingPath,
            evidence: evidencePath ?? renderedSummary,
            reason: matched ? nil : "expected_text_missing"
        )
    }

    @MainActor
    private static func evaluateVerifier(
        assertion: TaskValidationAssertion,
        plan: TaskPlanPayload,
        task: AgentTask,
        run: TaskRun?,
        modelContext: ModelContext,
        workspacePath: String,
        verifierRuntime: AgentUtilityRuntimeConfiguration?
    ) async -> TaskValidationAssertionEventPayload {
        var configuration = verifierRuntime ?? AgentUtilityRuntimeConfiguration(
            runtime: task.resolvedRuntimeID,
            model: task.model,
            project: .of(task)
        )
        configuration.project = .of(task)
        let startedPayload = TaskVerifierEventPayload(
            version: 1,
            planID: plan.planID,
            assertionID: assertion.id,
            runtime: configuration.runtime.rawValue,
            model: configuration.model,
            result: "started",
            summary: "Verifier review started.",
            evidence: nil
        )
        modelContext.insert(TaskEvent.structuredPayloadEvent(
            task: task,
            type: TaskVerifierEventTypes.started,
            payload: startedPayload,
            run: run
        ))
        AppLogger.audit(.verifierStarted, category: "Validation", taskID: task.id, fields: [
            "plan_id": plan.planID.uuidString,
            "assertion_id": assertion.id,
            "verifier_runtime": configuration.runtime.rawValue,
            "verifier_model": configuration.model,
            "worker_runtime": task.resolvedRuntimeID.rawValue
        ])

        let prompt = verifierPrompt(assertion: assertion, plan: plan, task: task, run: run)
        let result = await AgentUtilityRuntimeRunner.runPrompt(
            prompt,
            workspacePath: workspacePath,
            configuration: configuration,
            toolMode: .readOnly,
            project: .read
        )
        guard result.exitCode == 0 else {
            let summary = "Verifier failed to run: \(String(result.error.prefix(500)))"
            recordVerifierResult(
                eventType: TaskVerifierEventTypes.failed,
                auditEvent: .verifierFailed,
                planID: plan.planID,
                assertionID: assertion.id,
                configuration: configuration,
                result: "failed",
                summary: summary,
                evidence: result.error,
                task: task,
                run: run,
                modelContext: modelContext
            )
            return assertionPayload(
                assertion: assertion,
                planID: plan.planID,
                status: assertion.required ? "failed" : "skipped",
                summary: summary,
                evidence: result.error,
                reason: "verifier_runtime_failed"
            )
        }

        let parsed = parseVerifierOutput(result.output)
        recordVerifierResult(
            eventType: TaskVerifierEventTypes.completed,
            auditEvent: .verifierCompleted,
            planID: plan.planID,
            assertionID: assertion.id,
            configuration: configuration,
            result: parsed.result,
            summary: parsed.summary,
            evidence: result.output,
            task: task,
            run: run,
            modelContext: modelContext
        )
        let assertionStatus: String
        let reason: String?
        switch parsed.result {
        case "pass":
            assertionStatus = "passed"
            reason = nil
        case "needs_manual_review":
            assertionStatus = assertion.required ? "failed" : "skipped"
            reason = "verifier_needs_manual_review"
        default:
            assertionStatus = assertion.required ? "failed" : "skipped"
            reason = "verifier_failed_assertion"
        }
        let assertionPayload = assertionPayload(
            assertion: assertion,
            planID: plan.planID,
            status: assertionStatus,
            summary: parsed.summary,
            evidence: String(result.output.prefix(1000)),
            reason: reason
        )
        modelContext.insert(TaskEvent.structuredPayloadEvent(
            task: task,
            type: TaskValidationEventTypes.assertionReviewed,
            payload: assertionPayload,
            run: run
        ))
        AppLogger.audit(.validationAssertionReviewed, category: "Validation", taskID: task.id, fields: [
            "plan_id": plan.planID.uuidString,
            "assertion_id": assertion.id,
            "verifier_result": parsed.result,
            "status": assertionStatus,
            "verifier_runtime": configuration.runtime.rawValue,
            "verifier_model": configuration.model
        ], level: assertionStatus == "passed" ? .info : .warning)
        return assertionPayload
    }

    @MainActor
    private static func recordVerifierResult(
        eventType: String,
        auditEvent: AuditEvent,
        planID: UUID,
        assertionID: String,
        configuration: AgentUtilityRuntimeConfiguration,
        result: String,
        summary: String,
        evidence: String?,
        task: AgentTask,
        run: TaskRun?,
        modelContext: ModelContext
    ) {
        let payload = TaskVerifierEventPayload(
            version: 1,
            planID: planID,
            assertionID: assertionID,
            runtime: configuration.runtime.rawValue,
            model: configuration.model,
            result: result,
            summary: summary,
            evidence: evidence.map { String($0.prefix(1000)) }
        )
        modelContext.insert(TaskEvent.structuredPayloadEvent(
            task: task,
            type: eventType,
            payload: payload,
            run: run
        ))
        AppLogger.audit(auditEvent, category: "Validation", taskID: task.id, fields: [
            "plan_id": planID.uuidString,
            "assertion_id": assertionID,
            "verifier_runtime": configuration.runtime.rawValue,
            "verifier_model": configuration.model,
            "verifier_result": result
        ], level: result == "pass" ? .info : .warning)
    }

    @MainActor
    private static func verifierPrompt(
        assertion: TaskValidationAssertion,
        plan: TaskPlanPayload,
        task: AgentTask,
        run: TaskRun?
    ) -> String {
        let latestHandoff = TaskWorkerHandoffService.decode(
            task.events
                .filter { $0.type == TaskHandoffEventTypes.created || $0.type == TaskHandoffEventTypes.updated }
                .sorted { $0.timestamp > $1.timestamp }
                .first?.payload ?? ""
        )
        let fileChanges = (run?.fileChanges ?? task.runs.sorted { $0.startedAt < $1.startedAt }.flatMap(\.fileChanges))
            .suffix(20)
            .map { "- \($0.changeType): \($0.path)" }
            .joined(separator: "\n")
        let handoffSummary = latestHandoff.map { handoff in
            """
            Completed work: \(handoff.completedWork.joined(separator: "; "))
            Unfinished work: \(handoff.unfinishedWork.joined(separator: "; "))
            Blockers: \(handoff.blockers.joined(separator: "; "))
            Suggested next action: \(handoff.suggestedNextAction ?? "")
            """
        } ?? "No structured worker handoff recorded."
        return """
        You are ASTRA's independent verifier. Review the work as a read-only reviewer.

        Task goal:
        \(task.goal)

        Approved plan:
        \(plan.title)
        \(plan.goal)

        Assertion to review:
        ID: \(assertion.id)
        Required: \(assertion.required)
        Method: verifier
        Description: \(assertion.description)

        Worker handoff:
        \(handoffSummary)

        Changed files:
        \(fileChanges.isEmpty ? "No file changes recorded." : fileChanges)

        Latest run output:
        \(String((run?.output ?? "").prefix(3000)))

        Reply with one of these exact first-line results:
        PASS
        FAIL
        NEEDS_MANUAL_REVIEW

        After the first line, include a concise evidence summary and mention any assertion IDs you reviewed.
        """
    }

    private static func parseVerifierOutput(_ output: String) -> (result: String, summary: String) {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = trimmed
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "_") ?? ""
        let result: String
        if firstLine.hasPrefix("pass") {
            result = "pass"
        } else if firstLine.hasPrefix("needs_manual_review") || firstLine.hasPrefix("manual") {
            result = "needs_manual_review"
        } else {
            result = "fail"
        }
        let summary = trimmed.isEmpty ? "Verifier returned no output." : String(trimmed.prefix(1000))
        return (result, summary)
    }

    @MainActor
    private static func recordBehaviorEvent(
        type: String,
        auditEvent: AuditEvent,
        planID: UUID,
        assertionID: String,
        path: String?,
        evidencePath: String? = nil,
        summary: String,
        reason: String? = nil,
        task: AgentTask,
        run: TaskRun?,
        modelContext: ModelContext
    ) {
        let payload = TaskValidationBehaviorEventPayload(
            version: 1,
            planID: planID,
            assertionID: assertionID,
            path: path,
            url: path.map { URL(fileURLWithPath: $0).absoluteString },
            actionCount: 0,
            screenshotPath: nil,
            evidencePath: evidencePath,
            summary: summary,
            reason: reason
        )
        modelContext.insert(TaskEvent.structuredPayloadEvent(
            task: task,
            type: type,
            payload: payload,
            run: run
        ))
        AppLogger.audit(auditEvent, category: "Validation", taskID: task.id, fields: [
            "plan_id": planID.uuidString,
            "assertion_id": assertionID,
            "path": path ?? "none",
            "url": payload.url ?? "none",
            "action_count": String(payload.actionCount),
            "screenshot_path": payload.screenshotPath ?? "none",
            "evidence_path": evidencePath ?? "none",
            "failure_reason": reason ?? "none"
        ], level: type == TaskValidationBehaviorEventTypes.failed ? .warning : .info)
    }

    private static func renderedTextSummary(from content: String) -> String {
        let withoutScripts = content.replacingOccurrences(
            of: #"(?is)<(script|style)[^>]*>.*?</\1>"#,
            with: " ",
            options: .regularExpression
        )
        let withoutTags = withoutScripts.replacingOccurrences(
            of: #"(?s)<[^>]+>"#,
            with: " ",
            options: .regularExpression
        )
        let decoded = withoutTags
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
        return decoded
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .prefix(4000)
            .description
    }

    private static func writeBehaviorEvidence(
        assertionID: String,
        planID: UUID,
        sourcePath: String,
        expected: String,
        matched: Bool,
        renderedSummary: String,
        task: AgentTask,
        workspacePath: String
    ) -> String? {
        let base = TaskWorkspaceAccess(task: task).taskFolder.isEmpty
            ? workspacePath
            : TaskWorkspaceAccess(task: task).taskFolder
        guard !base.isEmpty else { return nil }
        let directory = (base as NSString).appendingPathComponent("validation-evidence")
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let safeID = assertionID
            .map { character in character.isLetter || character.isNumber || character == "-" || character == "_" ? character : "-" }
            .reduce(into: "") { $0.append($1) }
        let path = (directory as NSString).appendingPathComponent("\(safeID)-behavior.json")
        let payload: [String: Any] = [
            "version": 1,
            "planID": planID.uuidString,
            "assertionID": assertionID,
            "sourcePath": sourcePath,
            "expected": expected,
            "matched": matched,
            "renderedSummary": renderedSummary
        ]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
            return nil
        }
        do {
            try data.write(to: URL(fileURLWithPath: path), options: [.atomic])
            return path
        } catch {
            return nil
        }
    }

    private static func defaultFileSize(atPath path: String) -> UInt64? {
        guard let value = try? FileManager.default.attributesOfItem(atPath: path)[.size] else {
            return nil
        }
        if let number = value as? NSNumber {
            return number.uint64Value
        }
        return nil
    }

    private static func artifactCandidatePaths(
        _ path: String,
        task: AgentTask,
        workspacePath: String
    ) -> [String] {
        let taskFolder = TaskWorkspaceAccess(task: task).taskFolder
        var candidates: [String] = []
        if !taskFolder.isEmpty {
            candidates.append((taskFolder as NSString).appendingPathComponent(path))
        }
        if !workspacePath.isEmpty {
            candidates.append((workspacePath as NSString).appendingPathComponent(path))
        }
        return Array(NSOrderedSet(array: candidates)) as? [String] ?? candidates
    }

    private static func scopedExistingArtifactPath(
        _ path: String,
        task: AgentTask,
        workspacePath: String,
        allowDirectory: Bool
    ) -> (path: String?, rejectedOutOfScope: Bool, rejectedDirectory: Bool, checked: [String]) {
        let candidates = artifactCandidatePaths(path, task: task, workspacePath: workspacePath)
        var rejectedOutOfScope = false
        var rejectedDirectory = false
        for candidate in candidates {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory) else { continue }
            guard resolvedArtifactCandidateIsInScope(
                candidate,
                task: task,
                workspacePath: workspacePath
            ) else {
                rejectedOutOfScope = true
                continue
            }
            if isDirectory.boolValue && !allowDirectory {
                rejectedDirectory = true
                continue
            }
            return (candidate, false, false, candidates)
        }
        return (nil, rejectedOutOfScope, rejectedDirectory, candidates)
    }

    private static func resolvedArtifactCandidateIsInScope(
        _ candidate: String,
        task: AgentTask,
        workspacePath: String
    ) -> Bool {
        let resolvedCandidate = URL(fileURLWithPath: candidate)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        return validationArtifactScopeRoots(task: task, workspacePath: workspacePath).contains { root in
            resolvedCandidate == root || resolvedCandidate.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
    }

    private static func readScopedArtifactText(
        at path: String,
        task: AgentTask,
        workspacePath: String
    ) -> String? {
        guard let root = validationArtifactScopeRoot(
            containing: path,
            task: task,
            workspacePath: workspacePath
        ) else {
            return nil
        }
        return try? HostFileAccessBroker().readString(
            at: URL(fileURLWithPath: path),
            encoding: .utf8,
            intent: .astraManagedStorage(root: URL(fileURLWithPath: root, isDirectory: true))
        )
    }

    private static func validationArtifactScopeRoot(
        containing path: String,
        task: AgentTask,
        workspacePath: String
    ) -> String? {
        let resolvedPath = URL(fileURLWithPath: path)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        return validationArtifactScopeRoots(task: task, workspacePath: workspacePath).first { root in
            resolvedPath == root || resolvedPath.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
    }

    private static func validationArtifactScopeRoots(
        task: AgentTask,
        workspacePath: String
    ) -> [String] {
        let access = TaskWorkspaceAccess(task: task)
        let roots = [access.taskFolder, workspacePath]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map {
                URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)
                    .resolvingSymlinksInPath()
                    .standardizedFileURL
                    .path
            }
        return Array(NSOrderedSet(array: roots)) as? [String] ?? roots
    }

    private static func isScopedValidationArtifactPath(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\0") else {
            return false
        }

        let components = trimmed
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: false)
        return !components.contains("..")
    }

    private static func artifactAssertionAllowsDirectory(_ assertion: TaskValidationAssertion) -> Bool {
        let expected = assertion.expectedArtifactType?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_") ?? ""
        return ["directory", "folder", "dir"].contains(expected)
    }

    private static func latestPassingAssertionEvent(
        task: AgentTask,
        planID: UUID,
        assertionID: String
    ) -> TaskEvent? {
        task.events
            .filter { $0.type == TaskValidationEventTypes.assertionPassed }
            .compactMap { event -> (TaskEvent, TaskValidationAssertionEventPayload)? in
                guard let payload = decodeAssertionPayload(event.payload),
                      payload.planID == planID,
                      payload.assertionID == assertionID else {
                    return nil
                }
                return (event, payload)
            }
            .sorted { $0.0.timestamp > $1.0.timestamp }
            .first?
            .0
    }

    private static func assertionPayload(
        assertion: TaskValidationAssertion,
        planID: UUID,
        status: String,
        summary: String,
        command: String? = nil,
        exitCode: Int? = nil,
        path: String? = nil,
        evidence: String? = nil,
        reason: String? = nil
    ) -> TaskValidationAssertionEventPayload {
        TaskValidationAssertionEventPayload(
            version: 1,
            planID: planID,
            assertionID: assertion.id,
            scope: assertion.scope,
            stepID: assertion.stepID,
            method: assertion.method,
            required: assertion.required,
            status: status,
            summary: summary,
            command: command ?? assertion.command,
            exitCode: exitCode,
            path: path ?? assertion.path,
            evidence: evidence,
            reason: reason
        )
    }

    private static func decodeAssertionPayload(_ payload: String) -> TaskValidationAssertionEventPayload? {
        switch decodeAssertionPayloadResult(payload) {
        case .success(let decoded):
            decoded
        case .failure:
            nil
        }
    }

    static func decodeAssertionPayloadResult(
        _ payload: String
    ) -> Result<TaskValidationAssertionEventPayload, TaskEventPayloadDecodeError> {
        guard let data = payload.data(using: .utf8) else {
            return .failure(.invalidUTF8)
        }
        do {
            return .success(try TaskEventPayloadCodec.makeDecoder().decode(
                TaskValidationAssertionEventPayload.self,
                from: data
            ))
        } catch {
            return .failure(.decodingFailed(error.localizedDescription))
        }
    }

    private static func firstNonEmpty(_ values: String?...) -> String {
        for value in values {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }

    private static func encode<T: Encodable>(_ payload: T) -> String {
        TaskEvent.payloadString(payload)
    }

    private static func isoTimestamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}
