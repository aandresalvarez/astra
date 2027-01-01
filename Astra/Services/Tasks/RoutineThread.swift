import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// "The same task": one task has every answer of a routine. The first run
/// becomes that task. A later run is added to it, and its own task stays closed
/// as the owner of its history (`RoutineMergedRuns` keeps it out of the lists
/// when nothing in it is missing in the task that grows).
@MainActor
enum RoutineThread {
    enum Growing {
        case found(AgentTask)
        /// No run ended yet, or a person deleted the task: the next one is it.
        case notYet
        /// The store could not be read, or has two. Nothing is decided on that.
        case unclear
    }

    static func growing(of routine: TaskSchedule, in modelContext: ModelContext) -> Growing {
        guard let id = routine.sourceTaskID else { return .notYet }
        let owner = routine.workspace?.persistentModelID
        var descriptor = FetchDescriptor<AgentTask>(
            predicate: #Predicate<AgentTask> { $0.id == id && $0.workspace?.persistentModelID == owner }
        )
        descriptor.fetchLimit = 2
        guard let matches = try? modelContext.fetch(descriptor), matches.count < 2 else { return .unclear }
        return matches.first.map(Growing.found) ?? .notYet
    }

    // MARK: - The first run

    /// The task that grows has the plain name of the routine. A task of its own
    /// says when it ran.
    static func title(for routine: TaskSchedule, at date: Date, in modelContext: ModelContext) -> String {
        if routine.resultMode == .sameThread, case .notYet = growing(of: routine, in: modelContext) {
            return routine.name
        }
        return datedTitle(for: routine, at: date)
    }

    /// Whether a run that ended can be the task that grows. A failed one can:
    /// it says what went wrong, a person can reply in it, and the next run adds
    /// its answer there instead of leaving a second failed task. One that never
    /// started has nothing to show, and one that a person stopped is not wanted.
    static func canGrow(_ task: AgentTask) -> Bool {
        switch task.status {
        case .completed, .failed, .budgetExceeded: !task.runs.isEmpty
        case .draft, .queued, .running, .pendingUser, .cancelled: false
        }
    }

    static func adopt(_ task: AgentTask, for routine: TaskSchedule, at date: Date = Date()) {
        routine.sourceTaskID = task.id
        routine.updatedAt = date
        // Two runs can start before the first one ends, and a source can be
        // deleted while a run goes on: then the title still has the date.
        if task.title.hasPrefix("\(routine.name) — ") { task.title = routine.name }
    }

    // MARK: - Later runs

    /// Whether the answer of a routine's task went where it goes. What happens
    /// in that task afterwards is the conversation of a person, not a run.
    static func hasDelivered(_ task: AgentTask) -> Bool {
        let types: Set<String> = [TaskEventTypes.System.runtimeScheduleResultRouted.rawValue]
        // A read that failed must not deliver the same answer twice.
        guard let routed = try? TaskHistoryRead.checkedRecords(for: task, ofTypes: types) else { return true }
        return !routed.isEmpty
    }

    /// Whether the run of a routine ended after its first turn, so that its
    /// answer is still to be delivered: it waited for a person, or a person
    /// wrote while it worked. The first request says that a routine started the
    /// task. The verdict of the first turn cannot: a turn that waits has none,
    /// or one without the routine. A turn that is still to come ends it later.
    static func isRunThatWentOn(_ task: AgentTask, in modelContext: ModelContext) -> Bool {
        guard task.isLive, task.isTerminal, task.originScheduleID != nil,
              let requests = try? TaskTurnRequestRepository.requests(for: task, in: modelContext),
              requests.first?.kind == .scheduled, requests.allSatisfy(\.state.isTerminal),
              !endedBeforeReceipts(task) else { return false }
        return !hasDelivered(task)
    }

    /// Earlier versions delivered an answer without a mark. Such a run did its
    /// work in its first turn, which has no verdict either.
    private static func endedBeforeReceipts(_ task: AgentTask) -> Bool {
        guard let first = task.runs.min(by: { $0.startedAt < $1.startedAt }) else { return false }
        return first.status == .completed && RuntimeTurnSettlementService.verdict(for: first, task: task) == nil
    }

    /// The last turn, when it did the run of the routine again ("Retry") or
    /// went on with it ("Resume", or a permission that it waited for). Nil when
    /// it did not run again, and as soon as a person asked for something else.
    /// Nil too when a later answer was in the task by then: the turn can be
    /// about that one, and nothing says which.
    static func lastAttempt(of task: AgentTask, in modelContext: ModelContext) -> TaskRun? {
        guard let requests = try? TaskTurnRequestRepository.requests(for: task, in: modelContext),
              requests.count > 1, requests.first?.kind == .scheduled, let runID = requests.last?.runID,
              requests.dropFirst().allSatisfy({ isAnotherAttempt($0, in: task) }),
              let attempt = task.runs.first(where: { $0.id == runID }) else { return nil }
        let turns = Set(requests.compactMap(\.runID))
        guard !task.runs.contains(where: { !turns.contains($0.id) && $0.startedAt < attempt.startedAt }) else { return nil }
        return attempt
    }

    private static func isAnotherAttempt(_ request: TaskTurnRequest, in task: AgentTask) -> Bool {
        switch request.kind {
        case .retry:
            return true
        case .followUp:
            let source = TaskHistoryRead.record(id: request.sourceEventID, in: task)?.type
            return source == TaskEventTypes.ExecutionRequest.resume.rawValue
                || source == TaskEventTypes.ExecutionRequest.permissionResume.rawValue
        case .initial, .scheduled, .planStep:
            return false
        }
    }

    /// Whether the task that grows has all of a run: it gets the last answer
    /// and nothing else. The task of a run that took more than one turn, or
    /// where a person wrote, is the only place with the rest.
    static func isAddedWhole(_ task: AgentTask) -> Bool {
        guard task.runs.count == 1 else { return false }
        let types: Set<String> = [
            TaskEventTypes.Conversation.userMessage.rawValue, TaskPlanConversationEventTypes.userMessage
        ]
        return (try? TaskHistoryRead.checkedRecords(for: task, ofTypes: types))?.isEmpty == true
    }

    /// Of `runs`, the answers of a routine that were added to `task`. They are
    /// not turns of it, also when they are newer than its last one. No request
    /// of the task owns them, and the task that did the run has one that
    /// started at the same moment. What cannot be read is not one of them.
    /// `requests`: all those of the task.
    static func addedRuns(
        among runs: [TaskRun], in task: AgentTask, requests: [TaskTurnRequest], modelContext: ModelContext
    ) -> [TaskRun] {
        let turns = Set(requests.compactMap(\.runID))
        let copies = runs.filter { !turns.contains($0.id) }
        let starts = Set(copies.map(\.startedAt))
        guard let first = starts.min(), let last = starts.max() else { return [] }
        let id = task.id
        let owner = task.workspace?.persistentModelID
        let routines = (try? modelContext.fetch(FetchDescriptor<TaskSchedule>(
            predicate: #Predicate<TaskSchedule> { $0.sourceTaskID == id }
        )))?.filter { $0.workspace?.persistentModelID == owner }.map(\.id) ?? []
        guard !routines.isEmpty else { return [] }
        // The start of a run has no index, so this is one read for all of them.
        let ranThen = (try? modelContext.fetch(FetchDescriptor<TaskRun>(
            predicate: #Predicate<TaskRun> { $0.startedAt >= first && $0.startedAt <= last }
        ))) ?? []
        let answered = Set(ranThen.filter { other in
            guard starts.contains(other.startedAt), let source = other.task,
                  source.persistentModelID != task.persistentModelID,
                  source.workspace?.persistentModelID == owner, let routine = source.originScheduleID else { return false }
            return routines.contains(routine)
        }.map(\.startedAt))
        return copies.filter { answered.contains($0.startedAt) }
    }

    /// The next message to the agent carries the answers of the turn files, so a
    /// merged run needs one too. Without it the agent does not know what a
    /// person replies to.
    static func recordTurn(_ run: TaskRun, message: String, in growing: AgentTask) {
        let access = TaskWorkspaceAccess(task: growing)
        // A folder that is gone or not connected is not made anew for this.
        guard FileManager.default.fileExists(atPath: access.effectiveWorkspacePath) else { return }
        let folder = (try? access.ensureTaskFolder()) ?? ""
        let isSaved = SessionHistoryManager.recordTurn(
            taskFolder: folder,
            taskTitle: growing.title,
            turnMessage: message,
            output: run.output,
            tokensUsed: run.tokensUsed,
            costUSD: run.costUSD,
            fileChanges: run.fileChanges,
            redactions: AgentSensitiveRedactions.values(for: growing),
            durationMs: run.completedAt.map { Int($0.timeIntervalSince(run.startedAt) * 1000) },
            runID: run.id
        )
        guard !isSaved else { return }
        AppLogger.audit(.runtimePersistenceSummary, category: "Scheduler", taskID: growing.id, fields: [
            "operation": "routine_run_turn_file", "result": "not_written"
        ], level: .warning)
    }

    // MARK: - Runs merged by an earlier version

    /// Earlier versions closed a merged run without saying where its answer
    /// went. The copy in the growing task starts at the same moment as the run,
    /// which tells it from a task of its own that a person closed.
    /// Returns how many it marked.
    ///
    /// It runs at each launch. Most closed tasks that are left never match, so
    /// `defaults` remembers how many each routine had, and they are read again
    /// only when that number changes. An import of an older workspace brings
    /// tasks without the mark and so changes it.
    @discardableResult
    static func markRunsMergedBefore(in modelContext: ModelContext, defaults: UserDefaults) -> Int {
        let routines = (try? modelContext.fetch(FetchDescriptor<TaskSchedule>(
            predicate: #Predicate<TaskSchedule> { $0.sourceTaskID != nil }
        ))) ?? []
        let before = defaults.object(forKey: lookedAtKey) as? [String: Int] ?? [:]
        var lookedAt: [String: Int] = [:]
        var marked = 0
        for routine in routines where routine.resultMode == .sameThread {
            // A copy of a workspace has routines with the same IDs.
            let key = "\(routine.workspace?.id.uuidString ?? "")/\(routine.id.uuidString)"
            let closed = closedTasksWithoutMark(of: routine)
            guard let count = try? modelContext.fetchCount(closed) else { continue }
            guard count > 0, count != before[key] else {
                if count > 0 { lookedAt[key] = count }
                continue
            }
            guard case .found(let growing) = growing(of: routine, in: modelContext),
                  let tasks = try? modelContext.fetch(closed) else { continue }
            let merged = mark(tasks, addedTo: growing)
            lookedAt[key] = tasks.count - merged
            guard merged > 0 else { continue }
            marked += merged
            WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: routine.workspace, modelContext: modelContext)
        }
        if lookedAt != before { defaults.set(lookedAt, forKey: lookedAtKey) }
        return marked
    }

    private static let lookedAtKey = "routines.closedTasksLookedAt"

    private static func closedTasksWithoutMark(of routine: TaskSchedule) -> FetchDescriptor<AgentTask> {
        // The compiler of the CI gives up on these four with a plain `UUID`.
        let routineID: UUID? = routine.id
        let owner = routine.workspace?.persistentModelID
        let predicate = #Predicate<AgentTask> { task in
            task.isDone && task.originScheduleID == routineID && task.chainedFromID == nil
                && task.workspace?.persistentModelID == owner
        }
        return FetchDescriptor(predicate: predicate)
    }

    private static func mark(_ tasks: [AgentTask], addedTo growing: AgentTask) -> Int {
        let copies = Set(growing.runs.map(\.startedAt))
        let merged = tasks.filter { task in
            guard task.persistentModelID != growing.persistentModelID, let run = task.runs.first else { return false }
            return copies.contains(run.startedAt) && isAddedWhole(task)
        }
        for task in merged { task.chainedFromID = growing.id }
        return merged.count
    }

    // MARK: - Dates

    private static func datedTitle(for routine: TaskSchedule, at date: Date) -> String {
        "\(routine.name) — \(dateFormatter.string(from: date))"
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, h:mm a"
        return formatter
    }()
}

/// The closed tasks whose answer is in the task that grows. The lists leave
/// them out: a routine of every 15 minutes makes 96 in a day. When a person deletes the task that grew, they are seen again, because
/// they are then the only place with those answers.
struct RoutineMergedRuns {
    /// The copy of an imported workspace has tasks with the same IDs, so an ID
    /// alone can be the task of another workspace.
    private struct Place: Hashable {
        let workspace: PersistentIdentifier?
        let task: UUID
    }

    private let growing: Set<Place>

    /// `tasks`: all the tasks of each workspace, not a part of them. Reads one
    /// field of most tasks, and the store never.
    init(in tasks: [AgentTask]) {
        let targets = Set(tasks.compactMap(Self.target))
        growing = targets.isEmpty ? [] : Set(tasks.lazy.filter { targets.contains($0.id) }.map {
            Place(workspace: $0.workspace?.persistentModelID, task: $0.id)
        })
    }

    var isEmpty: Bool { growing.isEmpty }

    func contains(_ task: AgentTask) -> Bool {
        guard !growing.isEmpty, let target = Self.target(task) else { return false }
        return growing.contains(Place(workspace: task.workspace?.persistentModelID, task: target))
    }

    static func leftOut(of tasks: [AgentTask]) -> [AgentTask] {
        let merged = RoutineMergedRuns(in: tasks)
        return merged.isEmpty ? tasks : tasks.filter { !merged.contains($0) }
    }

    /// The task that has the answer. A task of a template chain names the one
    /// before it in the same field, but no routine started it.
    static func target(_ task: AgentTask) -> UUID? {
        guard let target = task.chainedFromID, task.originScheduleID != nil, task.isDone else { return nil }
        return target
    }
}
