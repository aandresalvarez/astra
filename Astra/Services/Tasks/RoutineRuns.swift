import Foundation
import Observation
import SwiftData
import SwiftUI
import ASTRACore
import ASTRAModels

/// One run of a routine, as its page lists it.
struct RoutineRun: Identifiable, Equatable {
    enum State: Equatable, Sendable {
        case waiting, running, finished, needsPerson, failed, cancelled
    }

    let id: String
    let date: Date
    let state: State
    /// The first words of the answer, without marks. Empty when there is none.
    let answer: String
    /// The task that ran. Nil when it is gone.
    let ran: PersistentIdentifier?
    /// The task that has the answer: the one that grows, or its own. Nil when
    /// it is gone.
    let opens: PersistentIdentifier?

    var isActive: Bool { state == .waiting || state == .running }
}

/// The last runs of the routines of one workspace. `RoutineRunsFeed` keeps it
/// up to date while a page shows them.
///
/// It reads again when a routine starts a run or gets an answer, when one of
/// the listed tasks changes its status, and when a task comes or goes. What a
/// running task streams changes none of these.
@MainActor
@Observable
final class RoutineRunsModel {
    static let limit = 4

    private var byRoutine: [PersistentIdentifier: [RoutineRun]] = [:]

    @ObservationIgnored private var workspace: Workspace?
    @ObservationIgnored private var context: ModelContext?
    /// A context does not keep its store open, and a read comes later than the
    /// change that asks for it.
    @ObservationIgnored private var store: ModelContainer?
    @ObservationIgnored private var changes: SidebarTaskChangeObservation?
    @ObservationIgnored private let scheduler = SidebarTaskIndexRebuildScheduler()
    @ObservationIgnored private var listed: Set<PersistentIdentifier> = []
    @ObservationIgnored private var listedTasks: [AgentTask] = []
    /// Names the last read. An older one must not report changes any more.
    @ObservationIgnored private var observed = UUID()
    @ObservationIgnored private var viewers = 0
    @ObservationIgnored private var answers = RoutineRunAnswers()

    /// Reads of the store. A streamed answer must not add any.
    @ObservationIgnored private(set) var readCountForTesting = 0

    /// The newest first, `limit` at most.
    func runs(of routine: TaskSchedule) -> [RoutineRun] {
        byRoutine[routine.persistentModelID] ?? []
    }

    /// Whether one of its runs waits or goes on.
    func isRunning(_ routine: TaskSchedule) -> Bool { runs(of: routine).contains(where: \.isActive) }

    // MARK: - While a page shows them

    /// One page can come before the one it replaces is gone.
    func show(_ workspace: Workspace, in context: ModelContext) {
        viewers += 1
        follow(workspace, in: context)
    }

    func hide() {
        viewers = max(0, viewers - 1)
        guard viewers == 0 else { return }
        scheduler.cancel()
        observed = UUID()
        changes = nil
        listed = []
        listedTasks = []
        workspace = nil
        context = nil
        store = nil
    }

    func follow(_ workspace: Workspace, in context: ModelContext) {
        self.workspace = workspace
        self.context = context
        store = context.container
        changes = SidebarTaskChangeObservation(context: context) { [weak self] membershipChanged, updated, _ in
            // It also reports each save of a task that streams.
            guard let self, membershipChanged || updated.contains(where: self.listed.contains) else { return }
            self.scheduleRead()
        }
        read()
    }

    /// Where no save is announced (`SonomaSaveSignal`): a run whose task was
    /// deleted has to go. It reads nothing from the store.
    func tasksMayHaveChanged() {
        if listedTasks.contains(where: { !$0.isLive }) { scheduleRead() }
    }

    private func scheduleRead() {
        scheduler.schedule { [weak self] in self?.read() }
    }

    private func read() {
        guard let workspace, workspace.isLive, let context else { return }
        scheduler.noteRebuilt()
        readCountForTesting += 1
        let routines = workspace.schedules.filter(\.isLive)
        var reader = RoutineRunsReader(context: context, answers: answers)
        var found: [PersistentIdentifier: [RoutineRun]] = [:]
        for routine in routines { found[routine.persistentModelID] = reader.runs(of: routine, limit: Self.limit) }
        answers = reader.answers
        listed = Set(reader.tasks.map(\.persistentModelID))
        listedTasks = reader.tasks
        observe(workspace, routines: routines, tasks: reader.tasks)
        if found != byRoutine { byRoutine = found }
    }

    /// Reports the next change of what decides which runs there are.
    private func observe(_ workspace: Workspace, routines: [TaskSchedule], tasks: [AgentTask]) {
        let read = UUID()
        observed = read
        withObservationTracking {
            // A new routine, and one that is gone.
            _ = workspace.schedules.count
            for routine in routines {
                _ = (routine.fireCount, routine.runResultsJSON, routine.sourceTaskID, routine.resultMode)
            }
            for task in tasks { _ = (task.status, task.isDone, task.chainedFromID) }
        } onChange: { [weak self] in
            // It is called before the value is there.
            Task { @MainActor [weak self] in
                guard let self, self.observed == read else { return }
                self.scheduleRead()
            }
        }
    }
}

/// Put it behind a page of routines.
struct RoutineRunsFeed: View {
    let workspace: Workspace
    let model: RoutineRunsModel

    @Environment(\.modelContext) private var modelContext

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .background { SonomaSaveSignal<AgentTask> { model.tasksMayHaveChanged() } }
            .onAppear { model.show(workspace, in: modelContext) }
            .onDisappear { model.hide() }
            .onChange(of: workspace.persistentModelID) { model.follow(workspace, in: modelContext) }
    }
}

/// Reads the last runs of routines from the store, one small fetch for each.
@MainActor
struct RoutineRunsReader {
    let context: ModelContext
    private(set) var answers: RoutineRunAnswers
    /// The tasks that the runs come from.
    private(set) var tasks: [AgentTask] = []
    private var known: [UUID: AgentTask?] = [:]

    init(context: ModelContext, answers: RoutineRunAnswers = RoutineRunAnswers()) {
        self.context = context
        self.answers = answers
    }

    mutating func runs(of routine: TaskSchedule, limit: Int) -> [RoutineRun] {
        let newest = newestTasks(of: routine, limit: limit)
        tasks += newest
        // A task has one entry. Should it have more, the first one is its run.
        let results = Dictionary(routine.runResults.map { ($0.taskID, $0) }, uniquingKeysWith: { first, _ in first })
        var runs = newest.map { run(of: $0, routine: routine, result: results[$0.id.uuidString]) }
        runs += runsWithoutTask(results.values, routine: routine, newest: newest, limit: limit)
        return Array(runs.sorted { $0.date > $1.date }.prefix(limit))
    }

    private func newestTasks(of routine: TaskSchedule, limit: Int) -> [AgentTask] {
        let routineID = routine.id
        let owner = routine.workspace?.persistentModelID
        var descriptor = FetchDescriptor<AgentTask>(
            predicate: #Predicate<AgentTask> {
                $0.originScheduleID == routineID && $0.workspace?.persistentModelID == owner
            },
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        return ((try? context.fetch(descriptor)) ?? []).filter(\.isLive)
    }

    // MARK: - A run with a task

    private mutating func run(
        of task: AgentTask, routine: TaskSchedule, result: TaskSchedule.RunResult?
    ) -> RoutineRun {
        let growing = RoutineMergedRuns.target(task).flatMap { self.task($0, in: routine) }
        let runs = task.runs.sorted { $0.startedAt < $1.startedAt }
        let isActive = [.queued, .running, .pendingUser].contains(task.status)
        let state: RoutineRun.State
        // The turns of this run. A person can have asked more there later.
        let own: [TaskRun]
        if task.id == routine.sourceTaskID, let first = runs.first {
            // The answers of all later runs are here too, so what the routine
            // kept of this one says more than the order of the turns.
            own = [first]
            state = result.map { .init($0.status) } ?? .init(first.status)
        } else if let result {
            own = runs.filter { ($0.completedAt ?? $0.startedAt) <= result.date }
            state = .init(result.status)
        } else if isActive, RoutineThread.hasDelivered(task), let ended = runs.last(where: { $0.status != .running }) {
            own = runs.filter { $0.status != .running }
            state = .init(ended.status)
        } else {
            own = runs
            state = .init(task.status, isDone: task.isDone)
        }
        let kept = task.id == routine.sourceTaskID ? result.map { answers.text(ofResult: $0.summary) } ?? "" : ""
        return RoutineRun(
            id: task.id.uuidString,
            date: task.createdAt,
            state: state,
            answer: kept.isEmpty ? answers.answer(of: own, state: state) : kept,
            ran: task.persistentModelID,
            opens: (growing ?? task).persistentModelID
        )
    }

    // MARK: - A run whose task is gone

    private mutating func runsWithoutTask(
        _ results: some Collection<TaskSchedule.RunResult>, routine: TaskSchedule, newest: [AgentTask], limit: Int
    ) -> [RoutineRun] {
        let listed = Set(newest.map(\.id.uuidString))
        // With a full list, only a run that is newer than its last one matters.
        let oldest = newest.count < limit ? nil : newest.last?.createdAt
        var found: [RoutineRun] = []
        for result in results.sorted(by: { $0.date > $1.date }) where !listed.contains(result.taskID) {
            if let oldest, result.date <= oldest { break }
            // An older task that is still there has its place after the listed ones.
            if let id = UUID(uuidString: result.taskID), task(id, in: routine) != nil { continue }
            let state = RoutineRun.State(result.status)
            // The answer was copied to the task that grows, when there was one.
            let growing = routine.resultMode == .sameThread
                ? routine.sourceTaskID.flatMap { task($0, in: routine) } : nil
            found.append(RoutineRun(
                id: result.taskID,
                date: result.date,
                state: state,
                answer: answers.answer(ofResult: result.summary, state: state),
                ran: nil,
                opens: growing.flatMap { $0.createdAt <= result.date ? $0.persistentModelID : nil }
            ))
            if found.count == limit { break }
        }
        return found
    }

    private mutating func task(_ id: UUID, in routine: TaskSchedule) -> AgentTask? {
        if let task = known[id] { return task }
        let owner = routine.workspace?.persistentModelID
        var descriptor = FetchDescriptor<AgentTask>(
            predicate: #Predicate<AgentTask> { $0.id == id && $0.workspace?.persistentModelID == owner }
        )
        descriptor.fetchLimit = 1
        let task = (try? context.fetch(descriptor))?.first { $0.isLive }
        known[id] = .some(task)
        return task
    }
}

extension RoutineRun.State {
    init(_ status: TaskStatus, isDone: Bool = false) {
        switch status {
        // `isDone`: a person closed it before it had an answer.
        case .queued: self = isDone ? .cancelled : .waiting
        case .running: self = isDone ? .cancelled : .running
        case .pendingUser: self = isDone ? .cancelled : .needsPerson
        case .completed: self = .finished
        case .failed, .budgetExceeded: self = .failed
        case .cancelled, .draft: self = .cancelled
        }
    }

    init(_ status: RunStatus) {
        switch status {
        case .running: self = .running
        case .completed: self = .finished
        case .failed, .timeout, .budgetExceeded: self = .failed
        case .cancelled: self = .cancelled
        }
    }

    /// The status that a routine keeps of a run.
    init(_ status: String) {
        self = TaskStatus(rawValue: status).map { .init($0) } ?? .finished
    }
}

/// The first words of answers. An answer can be a whole document and does not
/// change when its run is over, so it is made short once.
struct RoutineRunAnswers {
    static let noReason = "It did not finish."
    static let budgetReached = "It reached its budget."

    private struct Key: Hashable {
        let run: UUID
        let length: Int
    }

    private var short: [Key: String] = [:]

    /// `runs`: from old to new.
    mutating func answer(of runs: [TaskRun], state: RoutineRun.State) -> String {
        for run in runs.reversed() where run.status != .running {
            let output = run.output
            guard !output.isEmpty else { continue }
            let key = Key(run: run.id, length: output.utf8.count)
            let text = short[key] ?? Self.text(from: output)
            short[key] = text
            if !text.isEmpty { return text }
        }
        guard state == .failed else { return "" }
        if runs.last?.status == .budgetExceeded { return Self.budgetReached }
        let reason = runs.last?.typedStopReason
        return TaskWaitingText.sentence(for: .init(stopReason: reason)) ?? Self.noReason
    }

    /// `summary`: the first characters of the answer, as the routine keeps them.
    func text(ofResult summary: String) -> String {
        summary == Self.noOutput ? "" : Self.text(from: summary)
    }

    func answer(ofResult summary: String, state: RoutineRun.State) -> String {
        let text = text(ofResult: summary)
        return text.isEmpty && state == .failed ? Self.noReason : text
    }

    /// One line without Markdown marks and without what is for ASTRA only.
    static func text(from output: String) -> String {
        let answer = TaskRunAnswerPresentationPolicy.summaryText(
            rawText: output, maxLength: WorkspaceContextPreview.sourceLimit
        )
        return WorkspaceContextPreview.text(from: answer)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// What `TaskQueue.routeScheduleResult` writes for a run without any.
    private static let noOutput = "No output"
}
