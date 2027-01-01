import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Where the answers of a routine go.
enum RoutineAnswers: Equatable, Sendable {
    /// One task that grows.
    case sameTask
    case newTaskEachTime
}

/// Which agent and model a routine uses.
enum RoutineAgent: Equatable, Sendable {
    /// What a new task uses on the day of the run.
    case asInNewTasks
    case fixed(AgentRuntimeID, model: String)
}

/// The task that a new routine starts from, and what was said there.
struct RoutineSource: Equatable, Sendable {
    let taskID: UUID
    let title: String
    let conversation: String
    /// What the task runs on, so that its repetition is the same work.
    var agent = RoutineAgent.asInNewTasks
    /// Nil for the one of a new task.
    var tokenBudget: Int?
    /// A routine with an agent of its own gets only the skills that it names.
    var skillIDs: [String] = []
}

/// A new routine, before it is saved.
struct RoutineDraft: Equatable, Sendable {
    var request = ""
    /// Empty: the first words of the request are its name.
    var name = ""
    var timing = RoutineTiming()
    var answers = RoutineAnswers.sameTask
    var source: RoutineSource?

    var canSave: Bool { !request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// Why a routine was not changed, in words for a person.
enum RoutineEditError: LocalizedError, Equatable {
    case notSaved
    /// It runs once, and that time has passed.
    case noTimeToCome
    case noRequest
    case workspaceArchived
    case removed
    case unknownModel(String, runtime: String)

    var errorDescription: String? {
        switch self {
        case .notSaved: "ASTRA could not save the routine. Nothing changed."
        case .noTimeToCome: "Choose a new day first."
        case .noRequest: "Write what to do each time first."
        case .workspaceArchived: "This workspace is archived. Restore it to change its routines."
        case .removed: "This routine was removed."
        case .unknownModel(let model, let runtime): "“\(model)” is not a model that \(runtime) offers here."
        }
    }
}

/// Every change to a routine. A change that cannot be saved throws, and leaves
/// the routine as it was.
@MainActor
struct RoutineEditor {
    typealias Persistence = @MainActor (Workspace?, ModelContext, [String: String]) throws -> Void

    let modelContext: ModelContext
    private let persist: Persistence
    private let defaults: UserDefaults

    /// `persist` lets a test make the save fail.
    init(modelContext: ModelContext, persist: Persistence? = nil, defaults: UserDefaults = .standard) {
        self.modelContext = modelContext
        self.defaults = defaults
        self.persist = persist ?? { workspace, context, fields in
            try WorkspacePersistenceCoordinator.saveAndAutoExportOrThrow(
                workspace: workspace, modelContext: context, auditFields: fields
            )
        }
    }

    // MARK: - New

    @discardableResult
    func create(_ draft: RoutineDraft, in workspace: Workspace, now: Date = Date()) throws -> TaskSchedule {
        guard workspace.isLive else { throw RoutineEditError.notSaved }
        guard !workspace.isArchived else { throw RoutineEditError.workspaceArchived }
        guard draft.canSave else { throw RoutineEditError.noRequest }
        guard draft.timing.next(after: now) != nil else { throw RoutineEditError.noTimeToCome }

        let request = draft.request.trimmingCharacters(in: .whitespacesAndNewlines)
        let routine = TaskSchedule(
            name: Self.name(draft.name, request: request),
            goal: request,
            workspace: workspace,
            tokenBudget: draft.source?.tokenBudget ?? RoutineRunAgent.tokenBudgetOfNewTask(defaults: defaults)
        )
        set(draft.source?.agent ?? .asInNewTasks, of: routine)
        routine.skillIDs = draft.source?.skillIDs ?? []
        routine.resultMode = Self.resultMode(for: draft.answers)
        // Also when each run is a task of its own: the task it was made from
        // shows the routine in its details.
        routine.sourceTaskID = draft.source?.taskID
        routine.conversationContext = draft.source?.conversation ?? ""
        draft.timing.write(to: routine, now: now)
        modelContext.insert(routine)
        do {
            try persist(workspace, modelContext, Self.fields("create", routine))
        } catch {
            routine.workspace = nil
            modelContext.delete(routine)
            workspace.noteListChanged(\.schedules)
            throw RoutineEditError.notSaved
        }
        var fields = [
            "event": "schedule_created",
            "source": draft.source == nil ? "routine_page" : "repeat_task",
            "workspace_id": workspace.id.uuidString,
            "schedule_type": routine.scheduleType.rawValue
        ]
        if let source = draft.source { fields["source_task_id"] = source.taskID.uuidString }
        AppLogger.audit(.taskStats, category: "UI", fields: fields)
        return routine
    }

    // MARK: - Changes

    func setRequest(_ text: String, of routine: TaskSchedule) throws {
        let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty else { throw RoutineEditError.noRequest }
        try change(routine, "request") {
            $0.routineInstructions = request
            // A run of a template takes its text from there and not from here,
            // so this text would never be used. Its skills stay.
            guard let templateID = $0.templateID else { return }
            if $0.skillIDs.isEmpty, let template = $0.workspace?.templates.first(where: { $0.id == templateID }) {
                $0.skillIDs = template.defaultSkillIDs
            }
            $0.templateID = nil
        }
    }

    func rename(_ routine: TaskSchedule, to name: String) throws {
        try change(routine, "name") { $0.name = Self.name(name, request: $0.requestText) }
    }

    /// A single run that is over is on again when it gets a time to come: it ran
    /// at its time, or later. One that a person turned off before that stays
    /// off. One that gets a time that has passed is off, or it would run at once.
    func setTiming(_ timing: RoutineTiming, of routine: TaskSchedule, now: Date = Date()) throws {
        try change(routine, "timing") {
            let isOver = $0.isSingleRunOver
            timing.write(to: $0, now: now)
            if timing.next(after: now) == nil {
                $0.isEnabled = false
            } else if isOver {
                $0.isEnabled = true
            }
        }
    }

    /// The routine keeps its task when each run gets a task of its own. When it
    /// comes back to the same task, it goes on there, and the runs that are
    /// already in it have their place.
    func setAnswers(_ answers: RoutineAnswers, of routine: TaskSchedule) throws {
        guard answers != routine.answers else { return }
        try change(routine, "answers") { $0.resultMode = Self.resultMode(for: answers) }
    }

    func setAgent(_ agent: RoutineAgent, of routine: TaskSchedule) throws {
        try change(routine, "agent") { set(agent, of: $0) }
    }

    /// A model that the person typed. One that the agent cannot run is refused:
    /// another one in its place would be a surprise.
    func setTypedModel(_ text: String, for runtime: AgentRuntimeID, of routine: TaskSchedule) throws {
        let model = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard RoutineRunAgent.chosen(runtime, model: model, defaults: defaults).model == model else {
            throw RoutineEditError.unknownModel(model, runtime: runtime.displayName)
        }
        try setAgent(.fixed(runtime, model: model), of: routine)
    }

    private func set(_ agent: RoutineAgent, of routine: TaskSchedule) {
        switch agent {
        case .asInNewTasks:
            routine.setAgentAsInNewTasks()
        case .fixed(let runtime, let model):
            let chosen = RoutineRunAgent.chosen(runtime, model: model, defaults: defaults)
            routine.runtimeID = chosen.runtime.rawValue
            routine.model = chosen.model
            routine.reasoningEffort = chosen.reasoningEffort
        }
    }

    func setNotes(_ text: String, of routine: TaskSchedule) throws {
        try change(routine, "notes") {
            $0.routineDescription = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Its runs then get what a new task with its text gets.
    func useSkillsOfWorkspace(_ routine: TaskSchedule) throws {
        try change(routine, "skills") { $0.skillIDs = [] }
    }

    /// 0 is no limit.
    func setTokenBudget(_ tokens: Int, of routine: TaskSchedule) throws {
        try change(routine, "token_budget") { $0.tokenBudget = max(0, tokens) }
    }

    func setFolders(_ paths: [String], of routine: TaskSchedule) throws {
        try change(routine, "folders") { $0.routinePaths = paths }
    }

    /// Turning it on moves it to its next time: it does not run at once for
    /// the time it was off.
    func setOn(_ isOn: Bool, _ routine: TaskSchedule, now: Date = Date()) throws {
        try change(routine, isOn ? "turn_on" : "turn_off") {
            if isOn, !$0.isEnabled {
                guard let next = RoutineTiming($0).next(after: now) else { throw RoutineEditError.noTimeToCome }
                $0.nextFireDate = next
            }
            $0.isEnabled = isOn
        }
    }

    /// Its tasks stay.
    func remove(_ routine: TaskSchedule) throws {
        try requireEditable(routine)
        let workspace = routine.workspace
        // A deletion that was not saved can only be taken back with everything
        // else that waits, so that is saved first.
        if modelContext.hasChanges {
            do { try persist(workspace, modelContext, Self.fields("remove_checkpoint", routine)) }
            catch { throw RoutineEditError.notSaved }
        }
        // Read before the deletion: SwiftData cannot put back a list that it
        // had not loaded.
        for other in workspace?.schedules ?? [] { _ = other.id }
        let fields = Self.fields("remove", routine)
        modelContext.delete(routine)
        do {
            try persist(workspace, modelContext, fields)
        } catch {
            modelContext.rollback()
            workspace?.noteListChanged(\.schedules)
            throw RoutineEditError.notSaved
        }
        workspace?.noteListChanged(\.schedules)
    }

    // MARK: - One way to change

    private func change(
        _ routine: TaskSchedule, _ operation: String, _ edit: (TaskSchedule) throws -> Void
    ) throws {
        try requireEditable(routine)
        let before = Values(routine)
        do {
            try edit(routine)
            routine.updatedAt = Date()
            try persist(routine.workspace, modelContext, Self.fields(operation, routine))
        } catch {
            before.putBack(in: routine)
            throw error as? RoutineEditError ?? .notSaved
        }
    }

    private func requireEditable(_ routine: TaskSchedule) throws {
        guard routine.isLive else { throw RoutineEditError.removed }
        guard routine.workspace?.isArchived != true else { throw RoutineEditError.workspaceArchived }
    }

    private static func name(_ name: String, request: String) -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? RoutineWords.name(from: request) : name
    }

    private static func resultMode(for answers: RoutineAnswers) -> ScheduleResultMode {
        answers == .sameTask ? .sameThread : .newTask
    }

    private static func fields(_ operation: String, _ routine: TaskSchedule) -> [String: String] {
        ["operation": "routine_\(operation)", "schedule_id": routine.id.uuidString]
    }

    /// What a change can touch.
    private struct Values {
        let name, goal, templateVariablesJSON, model: String
        let templateID: UUID?
        let runtimeID, reasoningEffort: String?
        let skillIDs: [String]
        let resultMode: ScheduleResultMode
        let scheduleType: ScheduleType
        let nextFireDate, updatedAt: Date
        let isEnabled: Bool
        let tokenBudget, intervalSeconds, dailyHour, dailyMinute, weeklyDayOfWeek: Int

        init(_ routine: TaskSchedule) {
            name = routine.name
            goal = routine.goal
            templateVariablesJSON = routine.templateVariablesJSON
            model = routine.model
            templateID = routine.templateID
            runtimeID = routine.runtimeID
            reasoningEffort = routine.reasoningEffort
            skillIDs = routine.skillIDs
            resultMode = routine.resultMode
            scheduleType = routine.scheduleType
            nextFireDate = routine.nextFireDate
            updatedAt = routine.updatedAt
            isEnabled = routine.isEnabled
            tokenBudget = routine.tokenBudget
            intervalSeconds = routine.intervalSeconds
            dailyHour = routine.dailyHour
            dailyMinute = routine.dailyMinute
            weeklyDayOfWeek = routine.weeklyDayOfWeek
        }

        func putBack(in routine: TaskSchedule) {
            routine.name = name
            routine.goal = goal
            routine.templateVariablesJSON = templateVariablesJSON
            routine.model = model
            routine.templateID = templateID
            routine.runtimeID = runtimeID
            routine.reasoningEffort = reasoningEffort
            routine.skillIDs = skillIDs
            routine.resultMode = resultMode
            routine.scheduleType = scheduleType
            routine.nextFireDate = nextFireDate
            routine.updatedAt = updatedAt
            routine.isEnabled = isEnabled
            routine.tokenBudget = tokenBudget
            routine.intervalSeconds = intervalSeconds
            routine.dailyHour = dailyHour
            routine.dailyMinute = dailyMinute
            routine.weeklyDayOfWeek = weeklyDayOfWeek
        }
    }
}

extension TaskSchedule {
    /// The skills that its runs get instead of the ones of a new task: its own
    /// list, or the one of its template.
    var namedSkillIDs: [String] {
        skillIDs.isEmpty ? skillIDsOfTemplate : skillIDs
    }

    fileprivate var skillIDsOfTemplate: [String] {
        guard let templateID else { return [] }
        return workspace?.templates.first { $0.id == templateID }?.defaultSkillIDs ?? []
    }
}

@MainActor
extension TaskSchedule {
    /// Whether its runs get the skills of the workspace without its list. They
    /// get none with an agent of their own, and a template has a list too.
    var canUseSkillsOfWorkspace: Bool {
        !skillIDs.isEmpty && agent == .asInNewTasks && skillIDsOfTemplate.isEmpty
    }

    var answers: RoutineAnswers { resultMode == .sameThread ? .sameTask : .newTaskEachTime }

    /// What its next run is asked, without the conversation it was made from.
    var requestText: String { templateText ?? routineInstructions }

    /// A run of a template is asked the text of the template and nothing else:
    /// not the notes of the routine, and not the conversation. False when the
    /// template is gone, because a run takes the text of the routine then.
    var runsATemplate: Bool { template != nil }

    /// Nil without a template.
    var templateText: String? {
        template.map { $0.resolveGoal($0.mainGoal, with: templateSubstitutionVariables) }
    }

    private var template: TaskTemplate? {
        templateID.flatMap { id in workspace?.templates.first { $0.isLive && $0.id == id } }
    }

    /// The mark is the empty model. A routine always had one, and a runtime
    /// cannot tell: an import writes one where there was none.
    var agent: RoutineAgent {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.isEmpty ? .asInNewTasks : .fixed(resolvedRuntimeID, model: model)
    }

    /// "Run now" before its time does not count: the run it waits for is still
    /// to come.
    fileprivate var isSingleRunOver: Bool {
        guard scheduleType == .once, let lastFiredAt else { return false }
        return lastFiredAt >= nextFireDate
    }

    fileprivate func setAgentAsInNewTasks() {
        runtimeID = nil
        model = ""
        reasoningEffort = nil
    }

    /// It is on, and there is a time to come. One that ran its only time has none.
    func nextRun(now: Date = Date(), calendar: Calendar = .current) -> Date? {
        guard isEnabled, workspace?.isArchived != true, nextFireDate < .distantFuture else { return nil }
        // A time that has just passed starts a run within seconds.
        return nextFireDate > now ? nextFireDate : RoutineTiming(self, calendar: calendar).next(after: now, calendar: calendar)
    }
}
