import Foundation
import Testing

/// A task's `events` and `artifacts` are lists that hang off the task, and
/// SwiftData loads such a list whole. On macOS 27 that is not only what a
/// reader pays: after every save, the next event created for the task loads
/// every event the task has, and so does asking the list for its count.
///
/// Measured on 2026-11-30 with a 77,000-event task (release build, idle Mac):
/// one event attached after a save, 0.8 to 0.9 s however it is attached; the
/// list's count, 0.78 s; the same count asked of the store, 3 ms; a save with
/// the list loaded, 0.17 to 0.2 s against under 4 ms without it. A turn saves
/// twelve times or more, each followed by a new event.
///
/// The cost ends only when rules stop depending on the list. Until then the
/// number of places that read it must not grow. A rule that needs history
/// asks `TaskHistoryRead` (or a fetch through `TaskOwnerPredicate`) for the
/// rows it uses: by type, by run, by id, or a count.
///
/// The tables hold each file's reads when the rule was written. A file may
/// read less than its entry says; it may not read more, and a file with no
/// entry may not read the list at all. An entry leaves when its file stops
/// reading the list.
///
/// The counter reads source text, not types. It strips comments and string
/// literals (code inside `\( )` stays), then counts `.events` and
/// `.artifacts` on a receiver it can tell is a task:
/// - a name ending in "task" (`task`, `launchTask`, `run.task`, `AgentTask`),
/// - a name the same file declares as an `AgentTask`, builds with
///   `AgentTask(` or binds to a value ending in `task`,
/// - the task itself, in a file that declares or extends `AgentTask`,
/// - a key path with no root (`\.events`), whatever it is applied to, since
///   its root is not in the text.
/// A task that reaches a function under another name through an inferred
/// type is not seen. Names are matched per file, not per scope, so a file
/// can count more than it reads; that only raises its own entry.
@Suite("A task's history is read by query, not through its whole list")
struct TaskWholeListReadFitnessTests {
    static let eventReads: [String: Int] = [
        "Astra/Models/AgentTask.swift": 1,
        "Astra/Models/AgentTaskForkService.swift": 3,
        "Astra/Models/TaskHistoryRead.swift": 2,
        "Astra/Models/TaskHygiene.swift": 1,
        "Astra/Models/TaskRequestBudget.swift": 1,
        "Astra/Services/Capabilities/TaskTurnIntentResolver.swift": 1,
        "Astra/Services/Git/GitHubReviewPublicationService.swift": 8,
        "Astra/Services/Git/TaskGitPullRequestPublishCoordinator.swift": 3,
        "Astra/Services/Persistence/OriginalGoalDeliveryClassifier.swift": 5,
        "Astra/Services/Persistence/SwiftDataTaskRollbackPreparation.swift": 1,
        "Astra/Services/Persistence/TaskEventTypeLookup.swift": 2,
        "Astra/Services/Persistence/TaskStoreMaintenance.swift": 1,
        "Astra/Services/Persistence/TaskWorkspaceAccess.swift": 2,
        "Astra/Services/Persistence/WorkspaceConfigManager+CodexUsageHistory.swift": 1,
        "Astra/Services/Persistence/WorkspaceConfigManager+TaskMirrorHistory.swift": 4,
        "Astra/Services/Persistence/WorkspaceConfigManager+TaskRecoveryMirror.swift": 2,
        "Astra/Services/Runtime/AgentPromptBuilder.swift": 1,
        "Astra/Services/Runtime/AgentRuntimeLaunchPreflight.swift": 2,
        "Astra/Services/Runtime/AgentRuntimeRunPersistence.swift": 1,
        "Astra/Services/Runtime/AutoConnectorOfferGrant.swift": 3,
        "Astra/Services/Runtime/BrokeredCredentialWithholding.swift": 3,
        "Astra/Services/Runtime/ExternalActionPromptContext.swift": 1,
        "Astra/Services/Runtime/LivePermissionApprovalRecovery.swift": 1,
        "Astra/Services/Runtime/ObjectiveAssessmentService.swift": 1,
        "Astra/Services/Runtime/PermissionApprovalResolutionService.swift": 1,
        "Astra/Services/Runtime/ProviderLaunchSignatureService.swift": 1,
        "Astra/Services/Runtime/RuntimePermissionApprovalGate.swift": 1,
        "Astra/Services/Runtime/RuntimeRecoveryPresentation.swift": 1,
        "Astra/Services/Runtime/RuntimeRecoveryService.swift": 1,
        "Astra/Services/Runtime/RuntimeSensitiveDataLaunchGate.swift": 1,
        "Astra/Services/Runtime/RuntimeSupervisionUsageRecorder.swift": 1,
        "Astra/Services/Runtime/RuntimeTurnSettlementService.swift": 5,
        "Astra/Services/Runtime/TaskPermissionContinuation.swift": 9,
        "Astra/Services/Runtime/TaskRuntimeOutcomeTransition.swift": 3,
        "Astra/Services/Tasks/CodexSessionUsageCorrectionAdmission.swift": 1,
        "Astra/Services/Tasks/CodexSessionUsageCorrectionService.swift": 1,
        "Astra/Services/Tasks/ConnectorMutationCoordinator.swift": 1,
        "Astra/Services/Tasks/DetachedLaunchHistory.swift": 2,
        "Astra/Services/Tasks/DetachedLaunchProjection.swift": 2,
        "Astra/Services/Tasks/ExecutionRequestSubmissionService.swift": 4,
        "Astra/Services/Tasks/MissionControlPresentation.swift": 1,
        "Astra/Services/Tasks/PendingTaskReviewPolicy.swift": 1,
        "Astra/Services/Tasks/TaskComposerCoordinator.swift": 1,
        "Astra/Services/Tasks/TaskExecutionLaunchSnapshotApplicator.swift": 1,
        "Astra/Services/Tasks/TaskForkPolicyService.swift": 1,
        "Astra/Services/Tasks/TaskLifecycleCoordinator.swift": 8,
        "Astra/Services/Tasks/TaskPlanService.swift": 3,
        "Astra/Services/Tasks/TaskPlanStateCacheSignature.swift": 1,
        "Astra/Services/Tasks/TaskQueue.swift": 2,
        "Astra/Services/Tasks/TaskWedgedWorkerLeaseReclaimer.swift": 1,
        "Astra/Services/Tasks/TaskWorktreeCleanupService.swift": 3,
        "Astra/Services/Tasks/TaskWorktreeService.swift": 4,
        "Astra/Services/Validation/MissionHardeningService.swift": 4,
        "Astra/Services/Validation/PlanStepCheckpointVerifier.swift": 1,
        "Astra/Services/Validation/ValidationService.swift": 3,
        "Astra/Views/ChatPanelView.swift": 2,
        "Astra/Views/NewTaskWorktreeComposerFlow.swift": 2,
        "Astra/Views/RuntimeEligibilityPreviewModifier.swift": 1,
        "Astra/Views/TaskMainView.swift": 1,
        "Astra/Views/TaskThreadSnapshot.swift": 3
    ]

    static let artifactReads: [String: Int] = [
        "Astra/Models/AgentTaskForkService.swift": 1,
        // Assigns the list once, in a context of its own off the main actor,
        // so the rows it deletes are detached first (see the file).
        "Astra/Services/Persistence/GeneratedDependencyArtifactRetirement.swift": 1,
        "Astra/Services/Persistence/SwiftDataTaskRollbackPreparation.swift": 1,
        "Astra/Services/Persistence/TaskArtifactPersistenceService.swift": 8,
        "Astra/Services/Persistence/TaskContextStateReferences.swift": 1,
        "Astra/Services/Persistence/TaskOutputObservation.swift": 1,
        "Astra/Services/Persistence/TaskRelatedOutputFolders.swift": 1,
        "Astra/Services/Persistence/WorkspaceConfigManager.swift": 1,
        "Astra/Services/Runtime/AgentPromptBuilder.swift": 1,
        "Astra/Services/Runtime/AgentRuntimeRunPersistence.swift": 1,
        "Astra/Services/Tasks/DetachedLaunchProjection.swift": 2,
        "Astra/Services/Tasks/MissionControlPresentation.swift": 1,
        "Astra/Services/Tasks/TaskExecutionLaunchSnapshotApplicator.swift": 2,
        "Astra/Services/Tasks/TaskForkManifestService.swift": 2,
        "Astra/Services/Tasks/TaskForkPolicyService.swift": 1,
        "Astra/Services/Tasks/TaskQueue+ScheduleResults.swift": 1,
        "Astra/Services/Tasks/TaskWorkerHandoffService.swift": 1,
        "Astra/Services/Validation/TaskDeliverableExpectation.swift": 1
    ]

    @Test("No file reads a task's event or artifact list in more places than it did")
    func wholeListReadsDoNotGrow() throws {
        let found = try Self.readsBySourceFile()
        for (list, allowed) in [("events", Self.eventReads), ("artifacts", Self.artifactReads)] {
            let counted = found[list] ?? [:]
            let grown = counted
                .filter { $0.value > (allowed[$0.key] ?? 0) }
                .map { "\($0.key): \($0.value), allowed \(allowed[$0.key] ?? 0)" }
                .sorted()
            #expect(grown.isEmpty, """
                New reads of a task's whole `\(list)` list: \(grown). Loading the list costs time in \
                proportion to the task's whole history, and keeps the next save and the next new row slow. \
                Fetch the rows the rule needs instead: `TaskHistoryRead`, or a query through `TaskOwnerPredicate`.
                """)
            let finished = allowed.keys.filter { counted[$0] == nil }.sorted()
            #expect(finished.isEmpty, "These files no longer read the `\(list)` list; remove their entries: \(finished)")
        }
    }

    @Test("The counter sees a task's list reads under the names a task goes by")
    func counterRecognizesTaskReceivers() {
        let reads = Self.reads(in: #"""
            func copy(from source: AgentTask, into draft: inout AgentTask?, run: TaskRun) {
                let count = task.events.count
                for event in launchTask.events where event.type == kind { }
                let keyPath = \AgentTask.events
                let files = task?.artifacts ?? []
                let paths = source.artifacts.map(\.path)
                draft?.events.removeAll()
                let forked = AgentTask(title: "copy")
                forked.events = []
                guard let owner = run.task else { return }
                let late = owner
                    .events
                    .filter { $0.run == nil }
                let every = tasks.flatMap(\.artifacts)
                let picked = task[keyPath: \.events]
            }
            """#)
        #expect(reads["events"] == 7)
        #expect(reads["artifacts"] == 3)
    }

    @Test("The counter sees the task's own reads where the task is declared or extended")
    func counterRecognizesImplicitSelf() {
        let reads = Self.reads(in: """
            extension AgentTask {
                var events: [TaskEvent] = []
                var messageCount: Int { events.filter { $0.type == kind }.count }
                var hasFiles: Bool { !self.artifacts.isEmpty }
                func record(events: [TaskEvent]) { store(events: events) }
            }
            """)
        #expect(reads["events"] == 2)
        #expect(reads["artifacts"] == 1)
    }

    @Test("The counter ignores comments, string text and other owners' lists")
    func counterIgnoresWhatIsNotARead() {
        let reads = Self.reads(in: #"""
            // task.events used to be read here
            /// `task.artifacts` is described, not read.
            /* task.events /* nested task.events */ still a comment task.artifacts */
            let page = page.events + tail.events
            let rows = TaskHistoryRead.events(for: task, runID: run.id)
            let attached = task.eventsByType
            let label = "task.events is slow"
            let raw = #"task.artifacts "quoted" \(task.events)"#
            let saved = journal.events
            """#)
        #expect(reads.isEmpty)
    }

    @Test("The counter keeps code that follows a string or sits inside one")
    func counterKeepsCodeAroundStrings() {
        let reads = Self.reads(in: ##"""
            let url = "https://example.com"; let count = task.events.count
            let line = "events: \(task.events.count) files: \(task.artifacts.count)"
            let block = """
                task.events is text here // and so is this
                \(task.events.count)
                """
            let raw = #"task.events \#(task.artifacts.count)"#
            let after = task.artifacts /* trailing */ .count
            let opens = #/task\.events/*not a comment/#; let first = task.events.first
            let slashes = ##/a//b/#c \/## task.events/##; let files = task.artifacts
            """##)
        #expect(reads["events"] == 4)
        #expect(reads["artifacts"] == 4)
    }

    static func reads(in text: String) -> [String: Int] {
        let code = code(in: text)
        let whole = NSRange(code.startIndex..., in: code)
        func captures(_ expression: NSRegularExpression, group: Int) -> [String] {
            expression.matches(in: code, range: whole).compactMap {
                Range($0.range(at: group), in: code).map { String(code[$0]) }
            }
        }
        var taskNames = Set<String>()
        for expression in taskNameDeclarations { taskNames.formUnion(captures(expression, group: 1)) }
        let declaresTask = taskDeclaration.firstMatch(in: code, range: whole) != nil

        var reads: [String: Int] = [:]
        for match in memberRead.matches(in: code, range: whole) {
            guard let receiver = Range(match.range(at: 1), in: code),
                  let list = Range(match.range(at: 2), in: code) else { continue }
            let name = String(code[receiver])
            let isTask = name.lowercased().hasSuffix("task") || taskNames.contains(name)
                || (declaresTask && name == "self")
            if isTask { reads[String(code[list]), default: 0] += 1 }
        }
        for list in captures(rootlessKeyPath, group: 1) { reads[list, default: 0] += 1 }
        if declaresTask {
            for list in captures(ownRead, group: 1) { reads[list, default: 0] += 1 }
        }
        return reads
    }

    private static func expression(_ pattern: String) -> NSRegularExpression {
        // The patterns are constants; one that does not compile is a mistake in this file.
        try! NSRegularExpression(pattern: pattern)
    }

    private static let name = "[A-Za-z_][A-Za-z0-9_]*"
    /// `receiver.events`, also across a line break or through `?` and `!`.
    private static let memberRead = expression(#"\b(\#(name))\s*[?!]?\s*\.\s*(events|artifacts)\b"#)
    /// A bare `events` or `artifacts` that is not a declaration, a label or another value's member.
    private static let ownRead = expression(#"(?<![\w.$\\])(?<!var\s)(?<!let\s)(events|artifacts)\b(?!\s*:)"#)
    /// `\.events`: strings are already emptied, so a backslash left in the code opens a key path.
    private static let rootlessKeyPath = expression(#"\\\s*\.\s*(events|artifacts)\b"#)
    private static let taskDeclaration = expression(#"\b(?:class|extension)\s+AgentTask\b"#)
    private static let taskNameDeclarations = [
        // `source: AgentTask`, `draft: inout AgentTask?`
        expression(#"\b(\#(name))\s*:\s*(?:inout\s+|borrowing\s+|consuming\s+)?AgentTask\b(?![\w.])"#),
        // `let forked = AgentTask(`
        expression(#"\b(?:let|var)\s+(\#(name))\s*=\s*(?:try[?!]?\s+)?AgentTask\s*\("#),
        // `let owner = event.task`, `guard let live = launchTask else`
        expression(#"\b(?:let|var)\s+(\#(name))\s*=\s*(?:try[?!]?\s+)?(?:\#(name)[?!]?\s*\.\s*)*[A-Za-z0-9_]*[tT]ask\b[?!]?(?![\w.(\[])"#)
    ]

    /// The text with comments dropped and string literals emptied. Code inside
    /// a string's `\( )` is kept, since it runs. Block comments nest; a raw
    /// string closes, and interpolates, only with its own number of `#`. A
    /// regex between `#/` and `/#` is emptied too. A regex between bare
    /// slashes is not recognized; the package does not enable that syntax.
    static func code(in text: String) -> String {
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        let quote = UInt8(ascii: "\""), hash = UInt8(ascii: "#"), slash = UInt8(ascii: "/")
        let star = UInt8(ascii: "*"), backslash = UInt8(ascii: "\\"), newline = UInt8(ascii: "\n")
        let open = UInt8(ascii: "("), close = UInt8(ascii: ")"), space = UInt8(ascii: " ")

        func at(_ position: Int, _ byte: UInt8) -> Bool { position < bytes.count && bytes[position] == byte }
        func hashes(from position: Int) -> Int {
            var count = 0
            while at(position + count, hash) { count += 1 }
            return count
        }

        func scanString(pounds: Int, multiline: Bool) {
            while index < bytes.count {
                let byte = bytes[index]
                if byte == backslash, hashes(from: index + 1) == pounds || pounds == 0 && !at(index + 1, hash) {
                    index += 1 + pounds
                    if at(index, open) {
                        index += 1
                        out.append(space)
                        scanCode(untilClosingParenthesis: true)
                        out.append(space)
                    } else {
                        index += 1
                    }
                    continue
                }
                if byte == quote {
                    let closes = multiline ? at(index + 1, quote) && at(index + 2, quote) : true
                    let length = multiline ? 3 : 1
                    if closes, hashes(from: index + length) >= pounds {
                        index += length + pounds
                        return
                    }
                }
                if byte == newline {
                    out.append(newline)
                    if !multiline { index += 1; return }
                }
                index += 1
            }
        }

        func scanCode(untilClosingParenthesis: Bool) {
            var depth = 0
            while index < bytes.count {
                let byte = bytes[index]
                if byte == hash, at(index + hashes(from: index), slash) {
                    // `#/.../#`: a regex's text, which may hold `//` or `/*`.
                    let pounds = hashes(from: index)
                    index += pounds + 1
                    while index < bytes.count, !(bytes[index] == slash && hashes(from: index + 1) >= pounds) {
                        if bytes[index] == newline { out.append(newline) }
                        index += bytes[index] == backslash ? 2 : 1
                    }
                    index = min(bytes.count, index + 1 + pounds)
                    out.append(space)
                    continue
                }
                if byte == slash, at(index + 1, slash) {
                    while index < bytes.count, bytes[index] != newline { index += 1 }
                    continue
                }
                if byte == slash, at(index + 1, star) {
                    var nesting = 1
                    index += 2
                    while index < bytes.count, nesting > 0 {
                        if bytes[index] == slash, at(index + 1, star) { nesting += 1; index += 2 }
                        else if bytes[index] == star, at(index + 1, slash) { nesting -= 1; index += 2 }
                        else {
                            if bytes[index] == newline { out.append(newline) }
                            index += 1
                        }
                    }
                    out.append(space)
                    continue
                }
                let pounds = byte == hash ? hashes(from: index) : 0
                if at(index + pounds, quote), byte == hash || byte == quote {
                    index += pounds
                    let multiline = at(index + 1, quote) && at(index + 2, quote)
                    index += multiline ? 3 : 1
                    out.append(space)
                    scanString(pounds: pounds, multiline: multiline)
                    out.append(space)
                    continue
                }
                if untilClosingParenthesis {
                    if byte == open { depth += 1 }
                    if byte == close {
                        if depth == 0 { index += 1; return }
                        depth -= 1
                    }
                }
                out.append(byte)
                index += 1
            }
        }

        scanCode(untilClosingParenthesis: false)
        return String(decoding: out, as: UTF8.self)
    }

    private static func readsBySourceFile() throws -> [String: [String: Int]] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appRoot = root.appendingPathComponent("Astra")
        let enumerator = try #require(FileManager.default.enumerator(at: appRoot, includingPropertiesForKeys: nil))
        var found: [String: [String: Int]] = [:]
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            guard text.contains("events") || text.contains("artifacts") else { continue }
            let relative = String(url.path.dropFirst(root.path.count + 1))
            for (list, count) in reads(in: text) {
                found[list, default: [:]][relative] = count
            }
        }
        return found
    }
}
