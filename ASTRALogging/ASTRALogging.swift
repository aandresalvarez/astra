import Foundation
import os

// MARK: - ASTRALogging
//
// Leaf SwiftPM target (Foundation + os only, zero back-dependencies) holding
// the app-independent pieces of ASTRA's logging system: log levels, the
// audit event catalog, trace-id generation, log categories, the message/
// field sanitizer, and the `LogEntry` record type.
//
// `AppLogger` itself (the enum that actually writes files, rotates them, and
// reads them back) stays in the `ASTRA` app target — it depends on
// `AppChannel`/`LoggingPreferences` (Settings) for its subsystem/channel
// naming and on `HostFileAccessBroker` (Security) for sandboxed file reads,
// neither of which belongs in a dependency-free leaf target. See
// `docs/architecture/swiftpm-target-extraction-models-persistence.md` for the
// full analysis and `Astra/Services/Diagnostics/Logger.swift` for the
// app-bound half.
//
// The app target re-exports everything here via a single
// `@_exported import ASTRALogging` in `Astra/Services/Diagnostics/Logger.swift`,
// so none of the hundreds of call sites across the app need an import change.

public extension Notification.Name {
    static let appLoggerDidAppendEntry = Notification.Name("AppLogger.didAppendEntry")
}

// MARK: - Log Level

public enum LogLevel: String, Comparable, CaseIterable, Sendable {
    case debug
    case info
    case warning
    case error

    public var osLogType: OSLogType {
        switch self {
        case .debug: return .debug
        case .info: return .info
        case .warning: return .default
        case .error: return .error
        }
    }

    public var symbol: String {
        switch self {
        case .debug: return "🔍"
        case .info: return "ℹ️"
        case .warning: return "⚠️"
        case .error: return "❌"
        }
    }

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        let order: [LogLevel] = [.debug, .info, .warning, .error]
        return order.firstIndex(of: lhs)! < order.firstIndex(of: rhs)!
    }
}

// MARK: - Audit Event

public enum AuditEvent: String, CaseIterable, Sendable {
    case appStarted = "app.started"
    case appActivated = "app.activated"
    case appInstallationPresented = "app.installation_presented"
    case appInstallationStarted = "app.installation_started"
    case appInstallationCompleted = "app.installation_completed"
    case appInstallationCancelled = "app.installation_cancelled"
    case appInstallationFailed = "app.installation_failed"
    case startupDiagnostics = "startup.diagnostics"
    case userAction = "user.action"
    case dataStoreSelected = "data.store.selected"
    case dataStoreRecovered = "data.store.recovered"
    case diagnosticsGenerated = "diagnostics.generated"
    case diagnosticsGenerationFailed = "diagnostics.generation_failed"
    case crashReportsRevealed = "crash_reports.revealed"

    case taskCreated = "task.created"
    case taskStarted = "task.started"
    case taskAssigned = "task.assigned"
    case taskDequeued = "task.dequeued"
    case taskResumed = "task.resumed"
    case taskCancelled = "task.cancelled"
    case taskInterrupted = "task.interrupted"
    case taskApproved = "task.approved"
    case taskRetried = "task.retried"
    case taskDeleted = "task.deleted"
    case taskCompleted = "task.completed"
    case taskFailed = "task.failed"
    case taskStats = "task.stats"
    case taskChained = "task.chained"
    case taskWorktreeSourceChanged = "task.worktree.source_changed"
    case taskStatusChanged = "task.status_changed"

    case workerStarted = "worker.started"
    case workerExited = "worker.exited"
    case workerBlocked = "worker.blocked"
    case workerTimeout = "worker.timeout"
    case workerBudgetExceeded = "worker.budget_exceeded"
    case workerSessionStarted = "worker.session_started"
    case workerSessionCleared = "worker.session_cleared"
    case workerLegacyExecutionReconciled = "worker.legacy_execution_reconciled"
    case workerProviderReservationsReleased = "worker.provider_reservations_released"
    case workerPermissionDenied = "worker.permission_denied"
    case workerEnvironmentInjected = "worker.environment_injected"
    /// A subagent's run ended; its `status` field says how. Deliberately not
    /// `task.completed` / `task.failed`: those are the parent task's verdict,
    /// and a lead can recover from a failed subagent and still succeed.
    case teamAgentEnded = "team.agent.ended"
    case runtimeCommandPlanned = "runtime.command_planned"
    case runtimeModelSelection = "runtime.model_selection"
    case runtimeModelAvailability = "runtime.model_availability"
    case runtimeMCPPolicy = "runtime.mcp_policy"
    case runtimeProviderDetected = "runtime.provider_detected"
    case runtimeStreamSummary = "runtime.stream_summary"
    case runtimeUnknownEvent = "runtime.unknown_event"
    /// An error the agent reported mid-stream. Deliberately not `task.failed`:
    /// a provider can emit several of these and still finish `exit_code=0`, so
    /// logging them as the task-level verdict made a successful run read as
    /// three separate failures in the diagnostics report.
    case runtimeAgentReportedError = "runtime.agent_reported_error"
    case runtimeEmptyOutput = "runtime.empty_output"
    case runtimeFailureDiagnostic = "runtime.failure_diagnostic"
    case runtimePersistenceSummary = "runtime.persistence_summary"
    case runtimeProgressState = "runtime.progress_state"
    case runtimeResourcesPlanned = "runtime.resources_planned"
    case runtimeStreamDebug = "runtime.stream_debug"
    case runtimeStreamDebugSample = "runtime.stream_debug_sample"
    case remoteWorkspacePreflight = "remote_workspace.preflight"
    case contextStateUpdated = "context.state_updated"
    case contextPromptDiagnostics = "context.prompt_diagnostics"

    case planCreated = "plan.created"
    case planUpdated = "plan.updated"
    case planApproved = "plan.approved"
    case planCancelled = "plan.cancelled"
    case planExecutionStarted = "plan.execution.started"
    case planExecutionCompleted = "plan.execution.completed"
    case planExecutionFailed = "plan.execution.failed"
    case planStepStateChanged = "plan.step.state_changed"
    case planStepBlocked = "plan.step.blocked"

    case specExtractionStarted = "spec.extraction_started"
    case specExtractionCompleted = "spec.extraction_completed"
    case specExtractionFailed = "spec.extraction_failed"
    case skillGenerated = "skill.generated"

    case validationStarted = "validation.started"
    case validationPassed = "validation.passed"
    case validationFailed = "validation.failed"
    case validationError = "validation.error"
    case validationContractCreated = "validation.contract.created"
    case validationContractUpdated = "validation.contract.updated"
    case validationAssertionDefined = "validation.assertion.defined"
    case validationAssertionStarted = "validation.assertion.started"
    case validationAssertionPassed = "validation.assertion.passed"
    case validationAssertionFailed = "validation.assertion.failed"
    case validationAssertionSkipped = "validation.assertion.skipped"
    case validationAssertionReviewed = "validation.assertion.reviewed"
    case validationContractPassed = "validation.contract.passed"
    case validationContractFailed = "validation.contract.failed"
    case validationBehaviorStarted = "validation.behavior.started"
    case validationBehaviorPassed = "validation.behavior.passed"
    case validationBehaviorFailed = "validation.behavior.failed"
    case validationBehaviorEvidenceAttached = "validation.behavior.evidence.attached"
    case deliverableVerificationPassed = "deliverable.verification.passed"
    case deliverableVerificationReviewNeeded = "deliverable.verification.review_needed"
    case deliverableVerificationFailed = "deliverable.verification.failed"
    case verifierStarted = "verifier.started"
    case verifierCompleted = "verifier.completed"
    case verifierFailed = "verifier.failed"
    case handoffCreated = "handoff.created"
    case handoffUpdated = "handoff.updated"
    case handoffMissing = "handoff.missing"
    case correctiveStepCreated = "corrective.step.created"
    case correctiveStepApproved = "corrective.step.approved"
    case correctiveStepDismissed = "corrective.step.dismissed"
    case correctiveTaskCreated = "corrective.task.created"
    case resourceLockRequested = "resource.lock.requested"
    case resourceLockWaiting = "resource.lock.waiting"
    case resourceLockAcquired = "resource.lock.acquired"
    case resourceLockReleased = "resource.lock.released"
    case missionActionApproved = "mission.action.approved"
    case missionActionDismissed = "mission.action.dismissed"
    case missionActionRetryRequested = "mission.action.retry_requested"
    case missionActionCorrectionCreated = "mission.action.correction_created"
    case missionMilestoneCreated = "mission.milestone.created"
    case missionMilestoneCompleted = "mission.milestone.completed"
    case missionCheckpointCreated = "mission.checkpoint.created"
    case missionAuditBundleCreated = "mission.audit_bundle.created"
    case roleProfileSelected = "role.profile.selected"
    case roleProfileChanged = "role.profile.changed"

    case connectorCreated = "connector.created"
    case connectorUpdated = "connector.updated"
    case connectorDeleted = "connector.deleted"
    case connectorSecretAdded = "connector.secret.added"
    case connectorSecretRejected = "connector.secret.rejected"
    case connectorSecretRemoved = "connector.secret.removed"
    case connectorTested = "connector.tested"

    case skillCreated = "skill.created"
    case skillDeleted = "skill.deleted"
    case skillSecretAdded = "skill.secret.added"
    case skillSecretRemoved = "skill.secret.removed"
    case skillToolPermissionChanged = "skill.tool_permission.changed"
    case localToolCreated = "local_tool.created"
    case localToolUpdated = "local_tool.updated"
    case localToolDeleted = "local_tool.deleted"
    case localToolTested = "local_tool.tested"
    case templateCreated = "template.created"
    case templateDeleted = "template.deleted"

    case pluginInstalled = "plugin.installed"
    case capabilityInstalled = "capability.installed"
    case capabilityEnableStarted = "capability.enable_started"
    case capabilityEnableFailed = "capability.enable_failed"
    case capabilityEnabled = "capability.enabled"
    case capabilityApprovalChanged = "capability.approval_changed"
    case capabilityDisableStarted = "capability.disable_started"
    case capabilityDisabled = "capability.disabled"
    case capabilityChatContext = "capability.chat_context"
    case capabilityResolved = "capability.resolved"
    case capabilityRuntimeIntegrity = "capability.runtime_integrity"
    case capabilityStorageRestoreFailed = "capability.storage_restore_failed"
    case mcpToolPolicyAllowed = "mcp.tool_policy.allowed"
    case mcpToolPolicyDenied = "mcp.tool_policy.denied"
    case workspaceImported = "workspace.imported"
    case workspaceExported = "workspace.exported"
    case workspaceRecovered = "workspace.recovered"
    case workspaceRecoveryFailed = "workspace.recovery_failed"
    case workspaceArchiveChanged = "workspace.archive_changed"
    case workspaceStoreBackedUp = "workspace.store_backed_up"
    case workspaceStoreMigrated = "workspace.store_migrated"
    case sshConnectionRefused = "workspace.ssh_connection_refused"

    case keychainSaveFailed = "keychain.save_failed"
    case keychainDeleteFailed = "keychain.delete_failed"
    case keychainSecretsMigrated = "keychain.secrets_migrated"
    case credentialJournalRecovered = "credential.journal_recovered"
    /// The dedicated keychain could not be opened, so every credential read is
    /// returning nil. Distinct from `keychainSaveFailed`: nothing failed to
    /// write, and no individual lookup reports an error — callers just see
    /// "no credential configured" for everything, which is why this needs its
    /// own event rather than being inferred from silence.
    case keychainUnavailable = "keychain.unavailable"

    case isolationPrepared = "isolation.prepared"
    case isolationCleanedUp = "isolation.cleaned_up"
    case isolationFailed = "isolation.failed"
    case sandboxApplied = "sandbox.applied"
    case sandboxSkipped = "sandbox.skipped"
    case sandboxFallback = "sandbox.fallback"
    case sandboxFailed = "sandbox.failed"
    case gitBranchCreated = "git.branch_created"
    case gitStageFile = "git.stage_file"
    case gitUnstageFile = "git.unstage_file"
    case gitCommit = "git.commit"
    case gitPush = "git.push"
    case gitPull = "git.pull"
    case gitCheckout = "git.checkout"
    case gitStatusRefresh = "git.status_refresh"
    case gitAuthoringStarted = "git.authoring_started"
    case gitAuthoringCompleted = "git.authoring_completed"
    case gitAuthoringFailed = "git.authoring_failed"
    case gitPullRequestLookup = "git.pull_request_lookup"
    case gitPullRequestCreate = "git.pull_request_create"
    case gitPullRequestComments = "git.pull_request_comments"
    case gitPullRequestAddressTask = "git.pull_request_address_task"
    case gitRepositoryScan = "git.repository_scan"
    case gitActiveRepositoryChanged = "git.active_repository_changed"
    case gitChangedFileOpenedInShelf = "git.changed_file_opened_in_shelf"
    case gitChangedFileDiffViewed = "git.changed_file_diff_viewed"
    case executionEnvironmentChanged = "execution_environment.changed"

    case schedulerStarted = "scheduler.started"
    case schedulerStopped = "scheduler.stopped"
    case scheduleFired = "schedule.fired"

    case appUpdateCheckStarted = "app_update.check_started"
    case appUpdateAvailable = "app_update.available"
    case appUpdateNotAvailable = "app_update.not_available"
    case appUpdateBlocked = "app_update.blocked"
    case appUpdateBackupCreated = "app_update.backup_created"
    case appUpdateInstallRequested = "app_update.install_requested"
    case threadSnapshotBuilt = "thread.snapshot_built"
    case chatScrollRecovered = "chat.scroll_recovered"
    case shelfBrowserNavigation = "shelf.browser.navigation"
    case shelfBrowserPreview = "shelf.browser.preview"
    case shelfBrowserContext = "shelf.browser.context"
    case shelfBrowserAction = "shelf.browser.action"
}

public enum AuditTrace {
    public static func make(_ prefix: String) -> String {
        let cleaned = prefix
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            .lowercased()
        let safePrefix = cleaned.isEmpty ? "trace" : cleaned
        return "\(safePrefix)-\(UUID().uuidString.prefix(8).lowercased())"
    }
}

public enum AppLogCategory {
    public static let all = [
        "App", "Audit", "Worker", "Queue", "UI", "Isolation", "Validation",
        "Reflection", "SSH", "Persistence", "PluginCatalog", "Scheduler",
        "Keychain", "Updater", "Performance", "Capabilities", "Browser",
        "Diagnostics", "Plan", "Git", "WorkspaceApps", "General"
    ]
}

// MARK: - Log Sanitizer

public enum LogSanitizer {
    public static let maxMessageLength = 600
    public static let maxFieldLength = 120
    private static let regexCacheLock = NSLock()
    private static var regexCache: [String: NSRegularExpression] = [:]

    public static func sanitize(_ text: String, maxLength: Int = maxMessageLength) -> String {
        var output = text
        output = replace(pattern: #"(?i)\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b"#, in: output, with: "[redacted-email]")
        output = replace(pattern: #"(?i)\bhttps?://[^/\s:@]+:[^@\s]+@[^\s]+"#, in: output, with: "[redacted-url]")
        output = replace(pattern: #"(?i)(authorization|bearer|token|api[_-]?key|secret|password|credential)\s*[:=]\s*['"]?[^'"\s,;)]+"#, in: output, with: "$1=[redacted-secret]")
        output = replace(pattern: #"\b[A-Z0-9_]*(TOKEN|SECRET|PASSWORD|API_KEY|ACCESS_KEY|PRIVATE_KEY|CREDENTIAL|AUTH)[A-Z0-9_]*\b"#, in: output, with: "[redacted-secret-key]")
        output = replace(pattern: #"/Users/[^,\s\)\"']+"#, in: output, with: "[redacted-path]")
        output = replace(pattern: #"(?<![A-Za-z0-9_])(?:/[A-Za-z0-9._ -]+){2,}"#, in: output, with: "[redacted-path]")
        output = replace(pattern: #"\b[A-Fa-f0-9]{32,}\b"#, in: output, with: "[redacted-token]")
        output = replace(pattern: #"\b[A-Za-z0-9_\-]{40,}\b"#, in: output, with: "[redacted-token]")
        output = output.replacingOccurrences(of: "\n", with: " ")
        output = output.replacingOccurrences(of: "\r", with: " ")
        while output.contains("  ") {
            output = output.replacingOccurrences(of: "  ", with: " ")
        }
        output = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if output.count > maxLength {
            output = String(output.prefix(maxLength)) + " [truncated]"
        }
        return output
    }

    public static func sanitizeFields(_ fields: [String: String], maxLength: Int = maxFieldLength) -> [String: String] {
        fields.reduce(into: [:]) { result, pair in
            let key = sanitizeFieldKey(pair.key)
            result[key] = sanitize(pair.value, maxLength: maxLength)
        }
    }

    private static func sanitizeFieldKey(_ key: String) -> String {
        let cleaned = key
            .filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "field" }
        let upper = cleaned.uppercased()
        if isSafeMetricKey(upper) {
            return cleaned
        }
        if upper.contains("TOKEN") || upper.contains("SECRET") || upper.contains("PASSWORD") || upper.contains("API_KEY") {
            return "redacted_key"
        }
        return cleaned
    }

    private static func isSafeMetricKey(_ upper: String) -> Bool {
        let unsafeFragments = [
            "API_TOKEN",
            "AUTH_TOKEN",
            "ACCESS_TOKEN",
            "REFRESH_TOKEN",
            "BEARER_TOKEN",
            "PRIVATE_TOKEN",
            "SECRET_TOKEN"
        ]
        if unsafeFragments.contains(where: upper.contains) {
            return false
        }
        let safeFragments = [
            "TOKEN_BUDGET",
            "TOKEN_COUNT",
            "TOKENS",
            "ESTIMATED_INPUT_TOKENS",
            "LAUNCH_OVERHEAD_TOKENS",
            "INPUT_TOKENS",
            "OUTPUT_TOKENS",
            "TOTAL_TOKENS"
        ]
        return safeFragments.contains { upper == $0 || upper.contains($0) }
    }

    private static func replace(pattern: String, in text: String, with replacement: String) -> String {
        guard let regex = compiledRegex(for: pattern) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
    }

    private static func compiledRegex(for pattern: String) -> NSRegularExpression? {
        regexCacheLock.lock()
        if let cached = regexCache[pattern] {
            regexCacheLock.unlock()
            return cached
        }
        regexCacheLock.unlock()

        guard let compiled = try? NSRegularExpression(pattern: pattern) else { return nil }

        regexCacheLock.lock()
        let regex = regexCache[pattern] ?? compiled
        regexCache[pattern] = regex
        regexCacheLock.unlock()
        return regex
    }

    public static var compiledRegexCountForTesting: Int {
        regexCacheLock.lock()
        defer { regexCacheLock.unlock() }
        return regexCache.count
    }

    public static func resetRegexCacheForTesting() {
        regexCacheLock.lock()
        regexCache.removeAll()
        regexCacheLock.unlock()
    }
}

// MARK: - Log Entry

public struct LogEntry: Identifiable, Codable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let level: String
    public let category: String
    public let message: String
    public let taskID: UUID?

    public init(level: LogLevel, category: String, message: String, taskID: UUID? = nil, timestamp: Date = Date()) {
        self.id = UUID()
        self.timestamp = timestamp
        self.level = level.rawValue
        self.category = category
        self.message = message
        self.taskID = taskID
    }

    public var logLevel: LogLevel {
        LogLevel(rawValue: level) ?? .info
    }

    public var formatted: String {
        let ts = Self.formatter.string(from: timestamp)
        let taskStr = taskID.map { " task:\(String($0.uuidString.prefix(8)))" } ?? ""
        return "[\(ts)] [\(level.uppercased())] [\(category)\(taskStr)] \(message)"
    }

    /// Durable log lines include the calendar date and UTC offset. The compact
    /// `formatted` representation remains suitable for live UI/console output,
    /// while persisted evidence must not infer every entry's day from a file's
    /// modification date after rotation or a midnight boundary.
    public var persistedFormatted: String {
        let ts = Self.persistedFormatter.string(from: timestamp)
        let taskStr = taskID.map { " task:\(String($0.uuidString.prefix(8)))" } ?? ""
        return "[\(ts)] [\(level.uppercased())] [\(category)\(taskStr)] \(message)"
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private static let persistedFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()
}
