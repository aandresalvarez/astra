import Foundation
import SwiftData
import ASTRACore

public enum TaskForkMode: String, Codable, CaseIterable, Sendable, Equatable {
    case conversationSharedFiles = "conversation_shared_files"
    case conversationWithFileCopies = "conversation_with_file_copies"
}

public struct TaskForkRepositorySnapshot: Codable, Sendable, Equatable {
    public let rootPath: String
    public let branch: String
    public let headSHA: String
    public let isDirty: Bool

    public init(rootPath: String, branch: String, headSHA: String, isDirty: Bool) {
        self.rootPath = rootPath
        self.branch = branch
        self.headSHA = headSHA
        self.isDirty = isDirty
    }
}

public struct TaskForkOptions: Sendable, Equatable {
    public let mode: TaskForkMode
    public let repository: TaskForkRepositorySnapshot?

    public init(
        mode: TaskForkMode = .conversationSharedFiles,
        repository: TaskForkRepositorySnapshot? = nil
    ) {
        self.mode = mode
        self.repository = repository
    }
}

public enum AgentTaskForkError: LocalizedError, Equatable {
    case targetRunMissing
    case targetRunStillRunning
    case repositoryFileCopyDenied
    case historicalFileCopyUnavailable
    case fileCopiesRequireWorkspace
    case manifestWriteFailed
    case sourceCheckoutReserved
    case sourceHistoryUnreadable

    public var errorDescription: String? {
        switch self {
        case .targetRunMissing:
            "The selected checkpoint no longer belongs to this conversation. Refresh and try again."
        case .targetRunStillRunning:
            "Wait for this step to finish before forking the conversation."
        case .repositoryFileCopyDenied:
            "Git repository files cannot be copied by conversation forking. Use the Git workspace controls for code isolation."
        case .historicalFileCopyUnavailable:
            "Independent file copies are only available from the latest checkpoint because ASTRA cannot reconstruct earlier versions of files that were later changed. Use shared files or fork from the latest step."
        case .fileCopiesRequireWorkspace:
            "Independent file copies need a workspace folder to copy into. Use shared files for this conversation."
        case .manifestWriteFailed:
            "ASTRA could not prepare the conversation checkpoint. No fork was created."
        case .sourceCheckoutReserved:
            "This conversation's worktree is being cleaned up. Try again once that finishes. No fork was created."
        case .sourceHistoryUnreadable:
            "ASTRA could not read this conversation's history. No fork was created."
        }
    }
}

/// Synchronous graph construction on the caller-owned context executor. UI callers
/// must use TaskForkCreationCoordinator.create, never share models across actors.
public enum AgentTaskForkService {
    private struct ForkManifestEventPayload: Encodable {
        public var sourceTaskID: String
        public var checkpointRunID: String
        public var checkpointRunIndex: Int
        public var manifestPath: String
        public var forkMode: String
    }

    public static func fork(
        from source: AgentTask,
        upToRun targetRun: TaskRun,
        options: TaskForkOptions = TaskForkOptions(),
        in context: ModelContext
    ) throws -> AgentTask {
        if options.repository != nil, options.mode == .conversationWithFileCopies {
            throw AgentTaskForkError.repositoryFileCopyDenied
        }
        // Without a workspace folder there is nowhere to copy into: the
        // manifest-writing branch below is skipped and `sourceToLocalPaths`
        // stays empty, so file-copy mode would silently degrade to shared
        // references. Fail instead of pretending to isolate.
        if options.mode == .conversationWithFileCopies,
           (source.workspace?.primaryPath ?? "").isEmpty {
            throw AgentTaskForkError.fileCopiesRequireWorkspace
        }

        let sortedRuns = source.runs.sorted(by: TaskRun.isChronologicallyOrdered)
        guard let cutoffIndex = sortedRuns.firstIndex(where: { $0.id == targetRun.id }) else {
            throw AgentTaskForkError.targetRunMissing
        }
        guard targetRun.status != .running else {
            throw AgentTaskForkError.targetRunStillRunning
        }
        if options.mode == .conversationWithFileCopies, cutoffIndex != sortedRuns.indices.last {
            throw AgentTaskForkError.historicalFileCopyUnavailable
        }
        // Before anything is built: a fork made from a history that could not
        // be read would carry a partial or empty conversation as if whole.
        let sourceEvents = try prefetchedEvents(for: source)
        let forked = AgentTask(
            title: "Fork of \(source.title)",
            goal: source.goal,
            workspace: source.workspace,
            tokenBudget: source.tokenBudget,
            model: source.model,
            runtime: source.resolvedRuntimeID,
            isolationStrategy: options.repository == nil ? source.isolationStrategy : .sameDirectory,
            validationStrategy: source.validationStrategy
        )
        forked.inputs = source.inputs
        forked.constraints = source.constraints
        forked.acceptanceCriteria = source.acceptanceCriteria
        forked.forkedFromID = source.id
        forked.skills = source.skills
        forked.skillSnapshotsJSON = source.skillSnapshotsJSON
        forked.runtimeID = source.runtimeID
        forked.runtimeExplicitlySelected = source.runtimeExplicitlySelected
        forked.reasoningEffort = source.reasoningEffort
        forked.testCommand = source.testCommand
        forked.maxTurns = source.maxTurns
        forked.useAgentTeam = source.useAgentTeam
        forked.teamSize = source.teamSize
        forked.teamInstructions = source.teamInstructions
        forked.templateID = source.templateID
        forked.templateHooksJSON = source.templateHooksJSON
        // Provider sessions and permission grants intentionally reset with the
        // newly constructed task. A conversation fork must never share an
        // operational provider session or task-scoped authorization.
        // A fork continues the source's line of work, so it stays in the same
        // worktree the source was pinned to. One cleanup is removing can't be
        // inherited, and a fork without it would carry the source's binding
        // onto no checkout, so none is created, as for chained tasks.
        guard TaskWorktreeCheckoutReservation.commit(source.executionRootPath, to: forked) else {
            throw AgentTaskForkError.sourceCheckoutReserved
        }
        forked.executionEnvironmentSnapshotJSON = source.executionEnvironmentSnapshotJSON
        forked.forkedAtRunIndex = cutoffIndex

        let stateInit = TaskForkStateInitializingSeam.required.initializeForkAsCompleted(
            taskID: forked.id,
            statusRawValue: forked.status.rawValue,
            at: Date()
        )
        if stateInit.applied,
           let newStatus = TaskStatus(rawValue: stateInit.statusRawValue),
           let updatedAt = stateInit.updatedAt {
            forked.status = newStatus
            forked.updatedAt = updatedAt
        }

        let runsToFork = Array(sortedRuns.prefix(through: cutoffIndex))
        var forkedRunsBySourceID: [UUID: TaskRun] = [:]
        var copiedRuns: [TaskRun] = []
        var totalTokens = 0
        var totalCost = 0.0

        for sourceRun in runsToFork {
            let newRun = TaskRun(task: forked)
            newRun.status = sourceRun.status
            newRun.startedAt = sourceRun.startedAt
            newRun.completedAt = sourceRun.completedAt
            newRun.tokensUsed = sourceRun.tokensUsed
            newRun.inputTokens = sourceRun.inputTokens
            newRun.outputTokens = sourceRun.outputTokens
            newRun.runtimeID = sourceRun.runtimeID
            newRun.providerVersion = sourceRun.providerVersion
            newRun.providerLaunchSignatureJSON = sourceRun.providerLaunchSignatureJSON
            newRun.setOutput(sourceRun.output)
            newRun.costUSD = sourceRun.costUSD
            newRun.fileChangesJSON = sourceRun.fileChangesJSON
            newRun.executionEnvironmentSnapshotJSON = sourceRun.executionEnvironmentSnapshotJSON
            newRun.stopReason = sourceRun.stopReason
            newRun.exitCode = sourceRun.exitCode
            forkedRunsBySourceID[sourceRun.id] = newRun
            copiedRuns.append(newRun)
            totalTokens += sourceRun.tokensUsed
            totalCost += sourceRun.costUSD
        }
        forked.tokensUsed = totalTokens
        forked.costUSD = totalCost

        let copiedRunIDs = runsToFork.map(\.id)
        let copiedRunIDSet = Set(copiedRunIDs)
        let cutoffDate = targetRun.completedAt ?? targetRun.startedAt
        let selectedEvents = sourceEvents
            .filter { event in
                if let runID = event.run?.id {
                    return copiedRunIDSet.contains(runID)
                }
                return event.timestamp <= cutoffDate
            }
        // Capture ordering values once. SwiftData property reads inside
        // the sort comparator otherwise multiply with history size.
        let orderingFacts: [(event: TaskEvent, timestamp: Date, id: String)] = selectedEvents.map {
            (event: $0, timestamp: $0.timestamp, id: $0.id.uuidString)
        }
        let eventsToFork = orderingFacts.sorted {
            $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp < $1.timestamp
        }.map { $0.event }
        // The ledger trusts only user-authored turns, including plan-mode chat.
        let attachments = deduplicatedPaths(
            TaskAttachmentLedger.entries(in: eventsToFork.map(TaskAttachmentLedger.EventFacts.init)).map(\.path)
        )
        let forkedWorkspacePath = forked.workspace?.primaryPath ?? ""
        let forkFolder = TaskFolderResolvingSeam.required.taskFolder(
            workspacePath: forkedWorkspacePath,
            taskID: forked.id
        )

        let manifest: TaskForkManifestSummary
        if forkedWorkspacePath.isEmpty {
            manifest = TaskForkManifestSummary(
                sourceTaskID: source.id,
                checkpointRunID: targetRun.id,
                checkpointRunIndex: cutoffIndex
            )
        } else {
            do {
                manifest = try TaskForkManifestWritingSeam.required.writeManifest(TaskForkManifestRequest(
                sourceTaskID: source.id,
                sourceWorkspacePath: source.workspace?.primaryPath ?? "",
                sourceArtifacts: source.artifacts.map { TaskForkArtifactFacts(createdAt: $0.createdAt, path: $0.path) },
                sourceInputs: source.inputs,
                sourceAttachments: attachments,
                forkedTaskID: forked.id,
                forkedWorkspacePath: forkedWorkspacePath,
                checkpointRunID: targetRun.id,
                checkpointRunStartedAt: targetRun.startedAt,
                checkpointRunCompletedAt: targetRun.completedAt,
                checkpointRunIndex: cutoffIndex,
                copiedRunIDs: copiedRunIDs,
                forkModeRawValue: options.mode.rawValue,
                repository: options.repository.map {
                    TaskForkRepositoryFacts(
                        rootPath: $0.rootPath,
                        branch: $0.branch,
                        headSHA: $0.headSHA,
                        isDirty: $0.isDirty
                    )
                }
                ))
            } catch {
                TaskForkManifestWritingSeam.required.removePreparedFork(taskFolder: forkFolder)
                AuditLoggingSeam.required.audit(.taskFailed, category: "Persistence", taskID: forked.id, fields: [
                    "reason": "fork_manifest_write_failed",
                    "error_type": String(describing: type(of: error))
                ], level: .error)
                throw AgentTaskForkError.manifestWriteFailed
            }
        }

        var manifestPathMapping = manifest.sourceToLocalPaths
        if options.mode == .conversationWithFileCopies {
            // Covers every spelling of a copied file: the manifest's recorded
            // paths, their tilde-expanded forms, the raw input strings, and
            // `~/` spellings of home-directory paths.
            let pathMapping = TaskForkPathRewriter.expandedMapping(
                manifest.sourceToLocalPaths,
                originalSpellings: source.inputs
            )
            forked.inputs = source.inputs.map {
                let normalized = normalizedInputPath($0)
                return pathMapping[$0] ?? pathMapping[normalized] ?? normalized
            }
            // Prompt builders replay task text alongside runs/events, so a
            // goal like "edit /tmp/report.md" must also point at the copy.
            forked.goal = TaskForkPathRewriter.rewrite(forked.goal, using: pathMapping)
            forked.constraints = forked.constraints.map { TaskForkPathRewriter.rewrite($0, using: pathMapping) }
            forked.acceptanceCriteria = forked.acceptanceCriteria.map { TaskForkPathRewriter.rewrite($0, using: pathMapping) }
            forked.teamInstructions = TaskForkPathRewriter.rewrite(forked.teamInstructions, using: pathMapping)
            for run in copiedRuns {
                run.setOutput(TaskForkPathRewriter.rewrite(run.output, using: pathMapping))
                rewriteFileChanges(in: run, using: pathMapping)
            }
            manifestPathMapping = pathMapping
            forked.inputs = deduplicatedPaths(forked.inputs + attachments.map {
                pathMapping[$0] ?? pathMapping[normalizedInputPath($0)] ?? normalizedInputPath($0)
            })
        } else {
            forked.inputs = deduplicatedPaths(forked.inputs + attachments)
        }

        // An attachment record only travels with its message: a follow-up
        // queued during the checkpoint run can land on the fork's side of the
        // cutoff while the message it belongs to does not.
        let forkedMessageIDs = Set(eventsToFork.filter {
            TaskAttachmentLedger.userAuthoredMessageTypes.contains($0.type)
        }.map(\.id))
        let eventsToCopy = eventsToFork.filter { event in
            guard event.type == TaskEventTypes.Conversation.attachments.rawValue else { return true }
            return TaskAttachmentsPayloadV1.decoded(from: event.payload)
                .map { forkedMessageIDs.contains($0.messageEventID) } ?? false
        }
        var copiedEvents: [TaskEvent] = eventsToCopy.map { sourceEvent in
            let copiedRun = sourceEvent.run.flatMap { forkedRunsBySourceID[$0.id] }
            // The worktree binding must keep naming the exact checkout the fork
            // stays pinned to, so its paths are never rewritten.
            let rewrittenPayload = sourceEvent.hasType(TaskEventTypes.Task.worktreePrepared)
                ? sourceEvent.payload
                : TaskForkPathRewriter.rewrite(sourceEvent.payload, using: manifestPathMapping)
            let newEvent = TaskEvent(
                task: forked,
                type: sourceEvent.type,
                payload: rewrittenPayload,
                run: copiedRun
            )
            newEvent.timestamp = sourceEvent.timestamp
            newEvent.agentName = sourceEvent.agentName
            newEvent.agentId = sourceEvent.agentId
            newEvent.teamName = sourceEvent.teamName
            return newEvent
        }
        remapAttachmentRecords(from: eventsToCopy, into: copiedEvents, using: manifestPathMapping)
        if let binding = TaskWorktreeBinding.eventForInheritance(from: source) {
            TaskWorktreeBinding.applyIsolation(to: forked, for: binding)
            if !eventsToCopy.contains(where: { $0.id == binding.id }) {
                copiedEvents.append(TaskWorktreeBinding.copy(binding, to: forked))
            }
        }

        copiedEvents.append(TaskEvent(
            task: forked,
            eventType: TaskEventTypes.Task.checkpoint,
            payload: "Forked conversation from task \(source.id.uuidString) after source run \(cutoffIndex + 1). Later source runs are not authoritative for this conversation.",
            run: forkedRunsBySourceID[targetRun.id]
        ))

        if !forkFolder.isEmpty {
            let manifestPath = TaskForkManifestWritingSeam.required.manifestPath(taskFolder: forkFolder)
            let payload = ForkManifestEventPayload(
                sourceTaskID: manifest.sourceTaskID.uuidString,
                checkpointRunID: manifest.checkpointRunID.uuidString,
                checkpointRunIndex: manifest.checkpointRunIndex,
                manifestPath: manifestPath,
                forkMode: options.mode.rawValue
            )
            let eventPayload = (try? String(
                data: JSONEncoder().encode(payload),
                encoding: .utf8
            )) ?? ""
            copiedEvents.append(TaskEvent(
                task: forked,
                type: "task.fork_manifest.created",
                payload: eventPayload,
                run: forkedRunsBySourceID[targetRun.id]
            ))
        }

        // Register the runs without links into the growing graph: inserting
        // them linked makes SwiftData rebuild the task's `runs` inverse again
        // and again on the main actor. Events keep their links. Nothing lists
        // a task's or a run's events (schema V22), so inserting them once
        // their task and runs are stored rebuilds nothing.
        // Keep the constructors above, including their redaction/session rules.
        for run in copiedRuns { run.task = nil }
        context.insert(forked)
        copiedRuns.forEach(context.insert)
        forked.runs = copiedRuns
        copiedEvents.forEach(context.insert)
        return forked
    }

    private static func prefetchedEvents(for task: AgentTask) throws -> [TaskEvent] {
        // One fetch by owner: pending edits count, and an imported task that
        // happens to share a UUID does not.
        guard let context = task.modelContext else {
            if task.launchHistoryUnreadable { throw AgentTaskForkError.sourceHistoryUnreadable }
            return TaskHistoryRead.events(for: task)
        }
        do {
            return try TaskEventOwnership.checkedHistory(of: task, in: context)
        } catch {
            throw AgentTaskForkError.sourceHistoryUnreadable
        }
    }

    /// Points each copied attachment record at the fork's copy of its message
    /// and at the fork's copies of its files. The payload is JSON with escaped
    /// slashes, which the text rewrite applied to other payloads cannot match.
    private static func remapAttachmentRecords(
        from sourceEvents: [TaskEvent],
        into copiedEvents: [TaskEvent],
        using pathMapping: [String: String]
    ) {
        let copiedIDsBySourceID = Dictionary(
            zip(sourceEvents.map(\.id), copiedEvents.map(\.id)),
            uniquingKeysWith: { first, _ in first }
        )
        for (source, copy) in zip(sourceEvents, copiedEvents)
        where source.type == TaskEventTypes.Conversation.attachments.rawValue {
            guard let payload = TaskAttachmentsPayloadV1.decoded(from: source.payload),
                  let messageID = copiedIDsBySourceID[payload.messageEventID] else { continue }
            copy.payload = TaskEvent.payloadString(payload.remapped(messageEventID: messageID) {
                TaskForkPathRewriter.rewrite($0, using: pathMapping)
            })
        }
    }

    private static func normalizedInputPath(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    private static func deduplicatedPaths(_ paths: [String]) -> [String] {
        var seen: Set<String> = []
        return paths.filter { seen.insert($0).inserted }
    }

    private static func rewriteFileChanges(in run: TaskRun, using mapping: [String: String]) {
        guard case .success(let changes) = run.fileChangesDecodeResult else { return }
        let rewritten = changes.map { change in
            StoredFileChange(
                id: change.id,
                path: mapping[change.path] ?? change.path,
                changeType: change.changeType,
                content: change.content,
                oldString: change.oldString,
                newString: change.newString,
                timestamp: change.timestamp
            )
        }
        run.fileChangesJSON = TaskEvent.payloadString(rewritten, fallback: run.fileChangesJSON)
    }
}
