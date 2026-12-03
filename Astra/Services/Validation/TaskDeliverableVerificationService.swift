import Foundation
import JavaScriptCore
import SwiftData
import ASTRAModels
import ASTRAPersistence
import ASTRACore

enum JavaScriptSyntaxCheckResult: Sendable, Equatable {
    case passed
    case failed(String)
    case unavailable(String)
}

/// How a script is loaded, when the file that carries it says so.
enum JavaScriptSourceKind: Sendable, Equatable {
    /// An HTML script that is not `type="module"`. A browser rejects module
    /// syntax here, so every syntax error is a real one.
    case classicScript
    /// An HTML `type="module"` script or an `.mjs` file.
    case module
    /// A standalone file that may be loaded as a module or as a script.
    case unknown
}

struct TaskDeliverableVerificationEnvironment: Sendable {
    var checkJavaScriptSyntax: @Sendable (
        _ source: String, _ sourceLabel: String, _ kind: JavaScriptSourceKind
    ) async -> JavaScriptSyntaxCheckResult

    static let live = TaskDeliverableVerificationEnvironment(
        checkJavaScriptSyntax: { source, sourceLabel, kind in
            TaskDeliverableVerificationService.checkJavaScriptSyntaxInProcess(
                source: source,
                sourceLabel: sourceLabel,
                kind: kind
            )
        }
    )
}

enum TaskDeliverableVerificationService {
    private static let maxInspectableBytes: UInt64 = 2 * 1024 * 1024

    /// The verdict, with the task folder already walked; see `evaluate(task:)`.
    @MainActor
    private static func evaluate(
        walkedTask task: AgentTask,
        run: TaskRun?,
        modelContext: ModelContext?,
        workspacePath: String?,
        environment: TaskDeliverableVerificationEnvironment
    ) async -> TaskDeliverableVerificationResult {
        // The task may have been deleted or cancelled while the folder was
        // read, and a deleted task's runs go with it; then nothing below may
        // touch either, or their context.
        let runIsLive = run.map { !$0.isDeleted && $0.modelContext != nil } ?? true
        guard runIsLive, !task.isDeleted, task.modelContext != nil, !RuntimeSettlementCancellation.isCancelled(task) else {
            return result(
                profile: .notRequired,
                level: .notApplicable,
                status: "skipped",
                canComplete: false,
                requiresHumanReview: false,
                summary: "Verification stopped: the task was cancelled or deleted.",
                checks: [],
                evidencePaths: [],
                run: runIsLive ? run : nil
            )
        }
        let requiredFilenames = TaskDeliverableExpectation.requiredOutputFilenames(task)
        // A follow-up after the task's request was met does not owe the
        // original deliverable again; it is still checked if it touched files.
        let deliveredEarlier = run.map { TaskDeliverableExpectation.followsUpDeliveredRequest($0, in: task) } ?? false
        let owedFilenames: Set<String> = deliveredEarlier ? [] : requiredFilenames
        let requiresDeliverableArtifact = !deliveredEarlier && TaskDeliverableExpectation.requiresDeliverableArtifact(
            task,
            requiredOutputFilenames: requiredFilenames
        )
        let taskAccess = TaskWorkspaceAccess(task: task)
        let searchedWorkspacePath = workspacePath ?? taskAccess.effectiveWorkspacePath
        let discoveredFiles = TaskOutputDiscovery.files(
            for: task,
            run: run,
            workspacePath: searchedWorkspacePath
        )
        // Verification reads the whole listing below. The rows are a record
        // of what this run wrote, so only those files are registered.
        let registration: TaskArtifactRegistration
        if let run {
            registration = .writtenBy(run, workspacePath: searchedWorkspacePath)
        } else {
            registration = .listed(limit: TaskArtifactRegistration.perRunLimit)
        }
        let artifactReconciliation = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
            discoveredFiles,
            for: task,
            registering: registration,
            modelContext: modelContext
        )
        // An exempt follow-up answers for what it touched, not for an older
        // task-folder artifact it never opened.
        let files = deliveredEarlier
            ? run.map {
                filesTouched(
                    by: $0,
                    from: artifactReconciliation.discoveredFiles,
                    workspacePath: searchedWorkspacePath,
                    taskFolder: taskAccess.taskFolder
                )
            } ?? []
            : artifactReconciliation.discoveredFiles
        let profile = profile(for: task, files: files, requiresArtifact: requiresDeliverableArtifact)

        guard requiresDeliverableArtifact || !files.isEmpty else {
            return result(
                profile: .notRequired,
                level: .notApplicable,
                status: "not_applicable",
                canComplete: true,
                requiresHumanReview: false,
                summary: "No standalone deliverable was required.",
                checks: [],
                evidencePaths: [],
                run: run
            )
        }

        guard !files.isEmpty else {
            return result(
                profile: profile,
                level: .noArtifact,
                status: "failed",
                canComplete: false,
                requiresHumanReview: false,
                summary: TaskDeliverableExpectation.missingDeliverableMessage(
                    for: task,
                    requiredFilenames: owedFilenames,
                    workspacePath: searchedWorkspacePath
                ),
                checks: [
                    TaskDeliverableCheck(
                        id: "artifact.discovery",
                        title: "Artifact discovery",
                        status: .failed,
                        summary: "No displayable task output artifact was found.",
                        path: nil
                    )
                ] + requiredFileChecks(requiredFilenames: owedFilenames, discoveredFilenames: []),
                evidencePaths: [],
                run: run
            )
        }

        var checks: [TaskDeliverableCheck] = [
            TaskDeliverableCheck(
                id: "artifact.discovery",
                title: "Artifact discovery",
                status: .passed,
                summary: "\(files.count) displayable task output artifact\(files.count == 1 ? "" : "s") found.",
                path: nil
            )
        ]
        if !owedFilenames.isEmpty {
            let discoveredFilenames = Set(files.map { URL(fileURLWithPath: $0.path).lastPathComponent.lowercased() })
            checks.append(contentsOf: requiredFileChecks(
                requiredFilenames: owedFilenames,
                discoveredFilenames: discoveredFilenames
            ))
        }

        let hostFileAccess = HostFileAccessBroker()
        let artifactRoots = [taskAccess.taskFolder, searchedWorkspacePath]
            .filter { !$0.isEmpty }
        for file in files.prefix(12) {
            let artifactRoot = artifactRoot(for: file, allowedRoots: artifactRoots)
                ?? URL(fileURLWithPath: taskAccess.taskFolder, isDirectory: true)
            checks.append(contentsOf: await checksForFile(
                file,
                environment: environment,
                hostFileAccess: hostFileAccess,
                artifactRoot: artifactRoot
            ))
        }

        let hasFailure = checks.contains { $0.status == .failed }
        let hasSyntaxPass = checks.contains { $0.id.contains("syntax") && $0.status == .passed }
        let needsReview = checks.contains { $0.status == .warning || $0.status == .skipped }
        let level: TaskDeliverableQualityLevel
        let status: String
        let canComplete: Bool
        let requiresHumanReview: Bool

        if hasFailure {
            level = .failed
            status = "failed"
            canComplete = false
            requiresHumanReview = false
        } else if hasSyntaxPass {
            level = .syntaxVerified
            status = needsReview ? "review_needed" : "passed"
            canComplete = true
            requiresHumanReview = needsReview
        } else if needsReview {
            level = .needsHumanReview
            status = "review_needed"
            canComplete = true
            requiresHumanReview = true
        } else {
            level = .artifactOnly
            status = "review_needed"
            canComplete = true
            requiresHumanReview = true
        }

        return result(
            profile: profile,
            level: level,
            status: status,
            canComplete: canComplete,
            requiresHumanReview: requiresHumanReview,
            summary: summary(for: level, fileCount: files.count, checks: checks),
            checks: checks,
            evidencePaths: files.map(\.path),
            run: run
        )
    }

    /// Every listing of the task folder in `evaluate(walkedTask:)` reads one real walk of it,
    /// taken off the main actor first: never the list kept from file events,
    /// which can be late or miss a change, so a verdict cannot rest on it.
    @MainActor
    static func evaluate(
        task: AgentTask,
        run: TaskRun?,
        modelContext: ModelContext? = nil,
        workspacePath: String? = nil,
        environment: TaskDeliverableVerificationEnvironment = .live
    ) async -> TaskDeliverableVerificationResult {
        let settlement = RuntimeSettlementExecutionScope.current
        let folderWalk = await TaskOutputDiscovery.freshWalk(of: TaskWorkspaceAccess(task: task).taskFolder) {
            settlement?.isCancelled == true
        }
        return await TaskFolderInventory.whileReadingAsync(folderWalk) {
            await evaluate(walkedTask: task, run: run, modelContext: modelContext,
                workspacePath: workspacePath, environment: environment)
        }
    }

    static func eventType(for result: TaskDeliverableVerificationResult) -> String? {
        switch result.status {
        case "passed":
            return TaskDeliverableVerificationEventTypes.passed
        case "review_needed":
            return TaskDeliverableVerificationEventTypes.reviewNeeded
        case "failed":
            return TaskDeliverableVerificationEventTypes.failed
        default:
            return nil
        }
    }

    static func encode(_ result: TaskDeliverableVerificationResult) -> String {
        let payload = TaskDeliverableVerificationEventPayload(
            version: result.version,
            profile: result.profile,
            level: result.level,
            status: result.status,
            canComplete: result.canComplete,
            requiresHumanReview: result.requiresHumanReview,
            summary: result.summary,
            checks: result.checks,
            evidencePaths: result.evidencePaths,
            runID: result.runID,
            verifiedAt: result.verifiedAt
        )
        return TaskEvent.payloadString(
            payload,
            fallback: result.summary,
            encoder: TaskEventPayloadCodec.makeISO8601Encoder()
        )
    }

    static func decode(_ payload: String) -> TaskDeliverableVerificationEventPayload? {
        TaskDeliverableVerificationCodec.decode(payload)
    }

    static func decodeResult(
        _ payload: String
    ) -> Result<TaskDeliverableVerificationEventPayload, TaskEventPayloadDecodeError> {
        TaskDeliverableVerificationCodec.decodeResult(payload)
    }

    /// Parses `source` with JavaScriptCore without running it.
    ///
    /// Settlement runs this check. Any process it launched there would leave
    /// the turn's tools unverified (`RuntimeSettlementExecutionScope`), which
    /// keeps the workspace reserved with nothing able to continue it. `node`
    /// can't be launched instead: it is found through `PATH`, so it could run
    /// anything. A parse starts nothing and executes none of the delivered code.
    ///
    /// The public JavaScriptCore API parses classic scripts only, so a module
    /// can't be checked. Whether a failure is a real error or just module
    /// syntax is decided by the parser, never by searching the text:
    /// a classic HTML script is always a real error; otherwise the parser's
    /// own diagnostic names `import`, `export` or `import.meta`, or the source
    /// parses once top-level `await` is allowed. Words inside strings and
    /// comments can't match either test.
    nonisolated static func checkJavaScriptSyntaxInProcess(
        source: String,
        sourceLabel: String,
        kind: JavaScriptSourceKind
    ) -> JavaScriptSyntaxCheckResult {
        guard let context = JSContext() else {
            return .unavailable("Could not start the JavaScript syntax checker for \(sourceLabel).")
        }
        guard let error = classicScriptError(source, context: context) else { return .passed }
        if kind != .classicScript, needsModuleParser(source, classicError: error.message, context: context) {
            let subject = kind == .module
                ? "is a JavaScript module"
                : "uses syntax that only a JavaScript module or CommonJS file accepts"
            return .unavailable("\(sourceLabel) \(subject), which ASTRA can't syntax-check without running another program. Review it.")
        }
        let line = error.line.map { " at line \($0)" } ?? ""
        return .failed("JavaScript syntax check failed for \(sourceLabel)\(line): \(error.message)")
    }

    private nonisolated static func classicScriptError(
        _ source: String,
        context: JSContext
    ) -> (message: String, line: Int32?)? {
        let script = JSStringCreateWithCFString(source as CFString)
        defer { JSStringRelease(script) }
        var exception: JSValueRef?
        if JSCheckScriptSyntax(context.jsGlobalContextRef, script, nil, 1, &exception) { return nil }
        let error = exception.flatMap { JSValue(jsValueRef: $0, in: context) }
        let line = error?.forProperty("line").flatMap { $0.isNumber ? $0.toInt32() : nil }
        return (error?.toString() ?? "SyntaxError", line)
    }

    /// Whether the classic parse stopped only at something a module accepts.
    /// The second parse covers top-level `await`, which has no diagnostic of
    /// its own, and an `import` or `export` that follows one.
    private nonisolated static func needsModuleParser(
        _ source: String,
        classicError: String,
        context: JSContext
    ) -> Bool {
        if isModuleSyntaxDiagnostic(classicError) { return true }
        guard let error = asyncFunctionBodyError(source, context: context) else { return true }
        return isModuleSyntaxDiagnostic(error)
    }

    /// JavaScriptCore's wording for an `export` declaration, a static `import`
    /// declaration and `import.meta` met in a classic script. The parser
    /// reports the token it stopped at, so this is not a search of the source.
    /// `InProcessJavaScriptSyntaxCheckTests` pins the wording against the
    /// system framework. Known gap: a dynamic `import()` call with three or
    /// more arguments shares the static-import wording.
    nonisolated static func isModuleSyntaxDiagnostic(_ message: String) -> Bool {
        message.contains("Unexpected keyword 'export'") || message.contains("import call expects")
            || message.contains("only valid inside modules")
    }

    /// The error from parsing the source as the body of an async function,
    /// where top-level `await`, `for await` and `return` are legal; nil when
    /// it parses. JavaScriptCore's own constructor builds the function, so a
    /// body can't close it early the way it could a text wrapper. Only
    /// ASTRA's constant expression is evaluated; the function is never called.
    private nonisolated static func asyncFunctionBodyError(_ source: String, context: JSContext) -> String? {
        guard let constructor = context.evaluateScript("(async function () {}).constructor"),
              constructor.isObject else { return "SyntaxError" }
        context.exception = nil
        defer { context.exception = nil }
        _ = constructor.construct(withArguments: [source])
        return context.exception?.toString()
    }

    private static func result(
        profile: TaskDeliverableProfile,
        level: TaskDeliverableQualityLevel,
        status: String,
        canComplete: Bool,
        requiresHumanReview: Bool,
        summary: String,
        checks: [TaskDeliverableCheck],
        evidencePaths: [String],
        run: TaskRun?
    ) -> TaskDeliverableVerificationResult {
        TaskDeliverableVerificationResult(
            version: 1,
            profile: profile,
            level: level,
            status: status,
            canComplete: canComplete,
            requiresHumanReview: requiresHumanReview,
            summary: bounded(summary, maxCharacters: 700),
            checks: checks.map {
                TaskDeliverableCheck(
                    id: bounded($0.id, maxCharacters: 80),
                    title: bounded($0.title, maxCharacters: 120),
                    status: $0.status,
                    summary: bounded($0.summary, maxCharacters: 500),
                    path: $0.path
                )
            },
            evidencePaths: Array(evidencePaths.prefix(20)),
            runID: run?.id,
            verifiedAt: Date()
        )
    }

    private static func profile(
        for task: AgentTask,
        files: [TaskOutputDiscoveredFile],
        requiresArtifact: Bool
    ) -> TaskDeliverableProfile {
        guard requiresArtifact || !files.isEmpty else { return .notRequired }
        let text = [
            task.title,
            task.goal,
            task.inputs.joined(separator: " "),
            task.acceptanceCriteria.joined(separator: " ")
        ]
            .joined(separator: " ")
            .lowercased()
        let kinds = Set(files.map(\.kind))
        if kinds.contains(.html) || text.contains("web page") || text.contains("webpage") || text.contains("javascript") {
            return .standaloneWebArtifact
        }
        if !kinds.isDisjoint(with: ["md", .markdown, .text, .pdf, .doc, .docx, .rtf]) ||
            text.contains("document") || text.contains("report") || text.contains("requirements") {
            return .documentArtifact
        }
        if !kinds.isDisjoint(with: [.javascript, "mjs", "cjs", .typescript, .tsx, .jsx, .swift, .python, "rb", "go", "rs"]) ||
            text.contains("script") || text.contains("code") {
            return .codeArtifact
        }
        if !kinds.isDisjoint(with: [.json, .csv, .tsv, .sql, .yaml, .yml]) ||
            text.contains("data") || text.contains("csv") || text.contains("json") {
            return .dataArtifact
        }
        return .genericArtifact
    }

    private static func checksForFile(
        _ file: TaskOutputDiscoveredFile,
        environment: TaskDeliverableVerificationEnvironment,
        hostFileAccess: HostFileAccessBroker,
        artifactRoot: URL
    ) async -> [TaskDeliverableCheck] {
        guard let size = fileSize(file.path), size > 0 else {
            return [
                TaskDeliverableCheck(
                    id: "artifact.nonempty",
                    title: "Artifact content",
                    status: .failed,
                    summary: "Artifact is empty.",
                    path: file.path
                )
            ]
        }
        guard size <= maxInspectableBytes else {
            return [
                TaskDeliverableCheck(
                    id: "artifact.size",
                    title: "Artifact size",
                    status: .warning,
                    summary: "Artifact is \(size) bytes; deterministic content probes skip files over \(maxInspectableBytes) bytes.",
                    path: file.path
                )
            ]
        }

        let ext = URL(fileURLWithPath: file.path).pathExtension.lowercased()
        let intent = HostFileAccessIntent.astraManagedStorage(root: artifactRoot)
        switch ext {
        case "html", "htm":
            return await htmlChecks(
                file,
                environment: environment,
                hostFileAccess: hostFileAccess,
                intent: intent
            )
        case "js", "mjs", "cjs":
            return await javascriptChecks(
                file,
                environment: environment,
                hostFileAccess: hostFileAccess,
                intent: intent
            )
        case "json":
            return jsonChecks(file, hostFileAccess: hostFileAccess, intent: intent)
        case "md", "markdown", "txt", "csv", "tsv", "sql", "css", "svg", "xml", "yaml", "yml":
            return readableTextChecks(file, hostFileAccess: hostFileAccess, intent: intent)
        default:
            return [
                TaskDeliverableCheck(
                    id: "artifact.probe",
                    title: "Artifact probe",
                    status: .warning,
                    summary: "ASTRA found this artifact but does not have a deterministic probe for .\(ext.isEmpty ? "file" : ext) files yet.",
                    path: file.path
                )
            ]
        }
    }

    /// What `run` wrote: every recorded change, including the task-folder
    /// differences it observed, resolved against the root it is relative to;
    /// then files whose timestamps fall in the run. A copy or extraction that
    /// preserves modification dates is still the run's own output, and a
    /// same-named file under another root is not.
    private static func filesTouched(
        by run: TaskRun,
        from files: [TaskOutputDiscoveredFile],
        workspacePath: String,
        taskFolder: String
    ) -> [TaskOutputDiscoveredFile] {
        let canonical: (String) -> String = { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path }
        let touched = Set(run.allFileChanges.compactMap {
            TaskOutputDiscovery.resolvedChangePath($0, workspacePath: workspacePath, taskFolder: taskFolder).map(canonical)
        })
        let inRunWindow = Set(TaskOutputDiscovery.filesChanged(during: run, from: files).map(\.path))
        return files.filter { touched.contains(canonical($0.path)) || inRunWindow.contains($0.path) }
    }

    private static func artifactRoot(
        for file: TaskOutputDiscoveredFile,
        allowedRoots: [String]
    ) -> URL? {
        let fileURL = URL(fileURLWithPath: file.path)
        let standardizedPath = fileURL.standardizedFileURL.path
        let resolvedPath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path

        for root in allowedRoots {
            let rootURL = URL(fileURLWithPath: root, isDirectory: true)
            let standardRoot = rootURL.standardizedFileURL.path
            let resolvedRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard (standardizedPath == standardRoot || standardizedPath.hasPrefix(standardRoot + "/")),
                  (resolvedPath == resolvedRoot || resolvedPath.hasPrefix(resolvedRoot + "/")) else {
                continue
            }
            return rootURL
        }
        return nil
    }

    private static func requiredFileChecks(
        requiredFilenames: Set<String>,
        discoveredFilenames: Set<String>
    ) -> [TaskDeliverableCheck] {
        guard !requiredFilenames.isEmpty else { return [] }

        let missing = requiredFilenames.subtracting(discoveredFilenames).sorted()
        return [
            TaskDeliverableCheck(
                id: "artifact.required_files",
                title: "Required deliverable files",
                status: missing.isEmpty ? .passed : .failed,
                summary: missing.isEmpty
                    ? "All explicitly requested deliverable files were found."
                    : "Missing explicitly requested deliverable file\(missing.count == 1 ? "" : "s"): \(missing.joined(separator: ", ")).",
                path: nil
            )
        ]
    }

    private static func htmlChecks(
        _ file: TaskOutputDiscoveredFile,
        environment: TaskDeliverableVerificationEnvironment,
        hostFileAccess: HostFileAccessBroker,
        intent: HostFileAccessIntent
    ) async -> [TaskDeliverableCheck] {
        guard let html = try? hostFileAccess.readString(
            at: URL(fileURLWithPath: file.path),
            encoding: .utf8,
            intent: intent
        ) else {
            return [unreadableCheck(path: file.path)]
        }

        var checks: [TaskDeliverableCheck] = []
        let lower = html.lowercased()
        let hasHTMLShell = lower.contains("<html") || lower.contains("<!doctype html")
        checks.append(TaskDeliverableCheck(
            id: "html.structure",
            title: "HTML structure",
            status: hasHTMLShell ? .passed : .warning,
            summary: hasHTMLShell
                ? "HTML artifact includes a document shell."
                : "HTML artifact is readable, but no <html> or <!doctype html> shell was found.",
            path: file.path
        ))

        let scripts = inlineScripts(in: html)
        let externalScriptCount = externalScriptReferences(in: html)
        if scripts.isEmpty {
            checks.append(TaskDeliverableCheck(
                id: "javascript.syntax.inline",
                title: "Inline JavaScript syntax",
                status: externalScriptCount > 0 ? .warning : .skipped,
                summary: externalScriptCount > 0
                    ? "HTML uses external scripts; ASTRA did not fetch or execute external resources."
                    : "No inline JavaScript was found to syntax-check.",
                path: file.path
            ))
            return checks
        }

        for (index, script) in scripts.enumerated() {
            guard script.isJavaScript else {
                // Data blocks (JSON, JSON-LD, import maps, templates) are not
                // JavaScript; node would reject them as syntax errors.
                checks.append(TaskDeliverableCheck(
                    id: "javascript.syntax.inline.\(index + 1)",
                    title: "Inline JavaScript syntax",
                    status: .skipped,
                    summary: "Inline script \(index + 1) has type \"\(script.type ?? "")\", which is not JavaScript; it was not syntax-checked.",
                    path: file.path
                ))
                continue
            }
            let trimmed = script.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                checks.append(TaskDeliverableCheck(
                    id: "javascript.syntax.inline.\(index + 1)",
                    title: "Inline JavaScript syntax",
                    status: .skipped,
                    summary: "Inline script \(index + 1) is empty.",
                    path: file.path
                ))
                continue
            }
            checks.append(await syntaxCheck(
                source: trimmed,
                sourceLabel: "\(file.relativePath) inline script \(index + 1)",
                kind: script.isModule ? .module : .classicScript,
                path: file.path,
                id: "javascript.syntax.inline.\(index + 1)",
                environment: environment
            ))
        }
        return checks
    }

    private static func javascriptChecks(
        _ file: TaskOutputDiscoveredFile,
        environment: TaskDeliverableVerificationEnvironment,
        hostFileAccess: HostFileAccessBroker,
        intent: HostFileAccessIntent
    ) async -> [TaskDeliverableCheck] {
        guard let source = try? hostFileAccess.readString(
            at: URL(fileURLWithPath: file.path),
            encoding: .utf8,
            intent: intent
        ) else {
            return [unreadableCheck(path: file.path)]
        }
        return [
            await syntaxCheck(
                source: source,
                sourceLabel: file.relativePath,
                kind: (file.path as NSString).pathExtension.lowercased() == "mjs" ? .module : .unknown,
                path: file.path,
                id: "javascript.syntax.file",
                environment: environment
            )
        ]
    }

    private static func syntaxCheck(
        source: String,
        sourceLabel: String,
        kind: JavaScriptSourceKind,
        path: String,
        id: String,
        environment: TaskDeliverableVerificationEnvironment
    ) async -> TaskDeliverableCheck {
        switch await environment.checkJavaScriptSyntax(source, sourceLabel, kind) {
        case .passed:
            return TaskDeliverableCheck(
                id: id,
                title: "JavaScript syntax",
                status: .passed,
                summary: "JavaScript syntax check passed.",
                path: path
            )
        case .failed(let detail):
            return TaskDeliverableCheck(
                id: id,
                title: "JavaScript syntax",
                status: .failed,
                summary: detail,
                path: path
            )
        case .unavailable(let detail):
            return TaskDeliverableCheck(
                id: id,
                title: "JavaScript syntax",
                status: .warning,
                summary: detail,
                path: path
            )
        }
    }

    private static func jsonChecks(
        _ file: TaskOutputDiscoveredFile,
        hostFileAccess: HostFileAccessBroker,
        intent: HostFileAccessIntent
    ) -> [TaskDeliverableCheck] {
        guard let data = try? hostFileAccess.readData(
            at: URL(fileURLWithPath: file.path),
            intent: intent
        ) else {
            return [unreadableCheck(path: file.path)]
        }
        do {
            _ = try JSONSerialization.jsonObject(with: data)
            return [
                TaskDeliverableCheck(
                    id: "json.syntax",
                    title: "JSON syntax",
                    status: .passed,
                    summary: "JSON parsed successfully.",
                    path: file.path
                )
            ]
        } catch {
            return [
                TaskDeliverableCheck(
                    id: "json.syntax",
                    title: "JSON syntax",
                    status: .failed,
                    summary: "JSON did not parse: \(error.localizedDescription)",
                    path: file.path
                )
            ]
        }
    }

    private static func readableTextChecks(
        _ file: TaskOutputDiscoveredFile,
        hostFileAccess: HostFileAccessBroker,
        intent: HostFileAccessIntent
    ) -> [TaskDeliverableCheck] {
        guard (try? hostFileAccess.readString(
            at: URL(fileURLWithPath: file.path),
            encoding: .utf8,
            intent: intent
        )) != nil else {
            return [unreadableCheck(path: file.path)]
        }
        return [
            TaskDeliverableCheck(
                id: "text.readable",
                title: "Text readability",
                status: .passed,
                summary: "Artifact is readable UTF-8 text.",
                path: file.path
            )
        ]
    }

    private static func unreadableCheck(path: String) -> TaskDeliverableCheck {
        TaskDeliverableCheck(
            id: "artifact.readable",
            title: "Artifact readability",
            status: .failed,
            summary: "Artifact could not be read as expected.",
            path: path
        )
    }

    private static func summary(
        for level: TaskDeliverableQualityLevel,
        fileCount: Int,
        checks: [TaskDeliverableCheck]
    ) -> String {
        let failed = checks.filter { $0.status == .failed }.count
        let warnings = checks.filter { $0.status == .warning || $0.status == .skipped }.count
        switch level {
        case .failed:
            return "Deliverable verification failed: \(failed) deterministic check\(failed == 1 ? "" : "s") failed."
        case .syntaxVerified:
            return warnings == 0
                ? "Deliverable syntax verified for \(fileCount) artifact\(fileCount == 1 ? "" : "s")."
                : "Deliverable syntax verified with \(warnings) review warning\(warnings == 1 ? "" : "s")."
        case .needsHumanReview:
            return "Deliverable artifact exists, but ASTRA needs human review because deterministic probes were incomplete."
        case .artifactOnly:
            return "Deliverable artifact exists, but no automated quality proof was recorded."
        case .noArtifact:
            return "No deliverable artifact was found."
        case .notApplicable:
            return "No standalone deliverable was required."
        case .runtimeVerified:
            return "Deliverable runtime behavior was verified."
        case .behaviorVerified:
            return "Deliverable behavior was verified."
        }
    }

    private static func fileSize(_ path: String) -> UInt64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? NSNumber else {
            return nil
        }
        return size.uint64Value
    }

    struct InlineScript: Equatable {
        var type: String?
        var body: String

        /// HTML runs a script as JavaScript only when its type is absent or
        /// empty, exactly `module`, or a JavaScript MIME type (surrounding
        /// whitespace ignored, parameters not allowed); any other type makes
        /// it an inert data block.
        /// https://html.spec.whatwg.org/multipage/scripting.html#prepare-the-script-element
        var isJavaScript: Bool {
            guard let type, !type.isEmpty else { return true }
            let mimeType = type.trimmingCharacters(in: Self.asciiWhitespace).lowercased()
            return Self.javascriptMIMETypes.contains(mimeType) || isModule
        }

        var isModule: Bool { type?.lowercased() == "module" }

        private static let asciiWhitespace = CharacterSet(charactersIn: "\t\n\u{0C}\r ")

        // https://html.spec.whatwg.org/multipage/scripting.html#javascript-mime-type
        private static let javascriptMIMETypes: Set<String> = [
            "application/ecmascript",
            "application/javascript",
            "application/x-ecmascript",
            "application/x-javascript",
            "text/ecmascript",
            "text/javascript",
            "text/javascript1.0",
            "text/javascript1.1",
            "text/javascript1.2",
            "text/javascript1.3",
            "text/javascript1.4",
            "text/javascript1.5",
            "text/jscript",
            "text/livescript",
            "text/x-ecmascript",
            "text/x-javascript"
        ]
    }

    static func inlineScripts(in html: String) -> [InlineScript] {
        var scripts: [InlineScript] = []
        var searchStart = html.startIndex
        while let openRange = html.range(
            of: "<script",
            options: [.caseInsensitive],
            range: searchStart..<html.endIndex
        ) {
            guard let tagEnd = html.range(of: ">", range: openRange.upperBound..<html.endIndex) else {
                break
            }
            let openingTag = html[openRange.lowerBound..<tagEnd.upperBound].lowercased()
            guard let closeRange = html.range(
                of: "</script",
                options: [.caseInsensitive],
                range: tagEnd.upperBound..<html.endIndex
            ) else {
                break
            }
            if !openingTag.contains("src=") {
                scripts.append(InlineScript(
                    type: scriptTypeAttribute(in: openingTag),
                    body: String(html[tagEnd.upperBound..<closeRange.lowerBound])
                ))
            }
            searchStart = closeRange.upperBound
        }
        return scripts
    }

    private static let scriptTypeAttributePattern = try? NSRegularExpression(
        pattern: #"\stype\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#,
        options: [.caseInsensitive]
    )

    private static func scriptTypeAttribute(in openingTag: String) -> String? {
        guard let regex = scriptTypeAttributePattern else { return nil }
        let range = NSRange(openingTag.startIndex..<openingTag.endIndex, in: openingTag)
        guard let match = regex.firstMatch(in: openingTag, range: range) else { return nil }
        for group in 1...3 {
            if let valueRange = Range(match.range(at: group), in: openingTag) {
                return String(openingTag[valueRange])
            }
        }
        return nil
    }

    private static func externalScriptReferences(in html: String) -> Int {
        var count = 0
        var searchStart = html.startIndex
        while let openRange = html.range(
            of: "<script",
            options: [.caseInsensitive],
            range: searchStart..<html.endIndex
        ) {
            guard let tagEnd = html.range(of: ">", range: openRange.upperBound..<html.endIndex) else {
                break
            }
            let openingTag = html[openRange.lowerBound..<tagEnd.upperBound].lowercased()
            if openingTag.contains("src=") {
                count += 1
            }
            searchStart = tagEnd.upperBound
        }
        return count
    }

    private static func bounded(_ text: String, maxCharacters: Int) -> String {
        let clean = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n\n\n", with: "\n\n")
        guard clean.count > maxCharacters else { return clean }
        return String(clean.prefix(maxCharacters)) + "..."
    }
}
