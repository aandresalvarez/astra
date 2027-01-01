import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Changes to a routine")
@MainActor
struct RoutineEditorTests {
    private struct SaveFailed: Error {}

    private let now = Calendar.current.date(from: DateComponents(year: 2027, month: 1, day: 4, hour: 12))!

    private func day(_ distance: Int) -> Date { Calendar.current.date(byAdding: .day, value: distance, to: now)! }

    private func editor(_ fixture: RoutineFixture) -> RoutineEditor {
        RoutineEditor(modelContext: fixture.context, persist: { _, context, _ in try context.save() }, defaults: fixture.defaults)
    }

    private func brokenEditor(_ fixture: RoutineFixture) -> RoutineEditor {
        RoutineEditor(modelContext: fixture.context, persist: { _, _, _ in throw SaveFailed() }, defaults: fixture.defaults)
    }

    // MARK: - New

    @Test("A new routine has what the draft says and uses the agent of new tasks")
    func create() throws {
        let fixture = try RoutineFixture()
        var draft = RoutineDraft()
        #expect(!draft.canSave)
        draft.request = "  Check the tickets. Write a summary.\n"
        #expect(draft.canSave)
        let routine = try editor(fixture).create(draft, in: fixture.workspace, now: now)

        #expect(routine.name == "Check the tickets")
        #expect(routine.routineInstructions == "Check the tickets. Write a summary.")
        #expect(routine.answers == .sameTask)
        #expect(routine.agent == .asInNewTasks)
        #expect(routine.skillIDs.isEmpty)
        #expect(routine.sourceTaskID == nil)
        #expect(routine.isEnabled)
        #expect(routine.nextFireDate == draft.timing.next(after: now))
        #expect(fixture.workspace.schedules.map(\.id) == [routine.id])
        #expect(!fixture.context.hasChanges)
    }

    @Test("A routine made from a task goes on in it and knows what was said there", arguments: [
        RoutineAnswers.sameTask, .newTaskEachTime
    ])
    func createFromTask(answers: RoutineAnswers) throws {
        let fixture = try RoutineFixture()
        let task = fixture.task("Tickets")
        task.model = "a-model-of-that-day"
        let draft = RoutineDraft(
            request: "Check them again", name: " Tickets ", answers: answers,
            source: RoutineSource(taskID: task.id, title: task.title, conversation: "User: check the tickets")
        )
        let routine = try editor(fixture).create(draft, in: fixture.workspace, now: now)
        #expect(routine.name == "Tickets")
        #expect(routine.answers == answers)
        #expect(routine.sourceTaskID == task.id)
        #expect(routine.conversationContext == "User: check the tickets")
        #expect(routine.agent == .asInNewTasks)
    }

    @Test("A routine made from a task runs with the agent, the budget and the skills of the task")
    func createWithAgentOfTask() throws {
        let fixture = try RoutineFixture()
        let task = fixture.task("Tickets")
        let model = RuntimeModelAvailability.defaultModel(for: .copilotCLI)
        let draft = RoutineDraft(
            request: "Check them again",
            source: RoutineSource(
                taskID: task.id, title: task.title, conversation: "", agent: .fixed(.copilotCLI, model: model),
                tokenBudget: 9_000, skillIDs: ["a-skill"]
            )
        )
        let routine = try editor(fixture).create(draft, in: fixture.workspace, now: now)
        #expect(routine.agent == .fixed(.copilotCLI, model: model))
        #expect(routine.tokenBudget == 9_000)
        #expect(routine.skillIDs == ["a-skill"])
    }

    @Test("A routine that cannot start or be saved is not there")
    func createRefused() throws {
        let fixture = try RoutineFixture()
        var draft = RoutineDraft(request: "Check the tickets")
        #expect(throws: RoutineEditError.notSaved) {
            try brokenEditor(fixture).create(draft, in: fixture.workspace, now: now)
        }
        #expect(throws: RoutineEditError.noRequest) {
            try editor(fixture).create(RoutineDraft(), in: fixture.workspace, now: now)
        }
        draft.timing.every = .once
        draft.timing.day = day(-1)
        #expect(throws: RoutineEditError.noTimeToCome) {
            try editor(fixture).create(draft, in: fixture.workspace, now: now)
        }
        draft.timing.day = day(1)
        fixture.workspace.archivedAt = now
        #expect(throws: RoutineEditError.workspaceArchived) {
            try editor(fixture).create(draft, in: fixture.workspace, now: now)
        }
        #expect(fixture.workspace.schedules.isEmpty)
        #expect(try fixture.context.fetchCount(FetchDescriptor<TaskSchedule>()) == 0)
    }

    // MARK: - Each change

    @Test("Each change is saved at once")
    func changes() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        routine.routineDescription = "For the team"
        routine.updatedAt = .distantPast
        try fixture.context.save()
        let editor = editor(fixture)

        try editor.setRequest(" Write two reports. ", of: routine)
        #expect(routine.routineInstructions == "Write two reports.")
        try editor.rename(routine, to: " Reports ")
        #expect(routine.name == "Reports")
        try editor.setAnswers(.newTaskEachTime, of: routine)
        #expect(routine.resultMode == .newTask)
        try editor.setAnswers(.sameTask, of: routine)
        #expect(routine.resultMode == .sameThread)
        try editor.setTokenBudget(40_000, of: routine)
        #expect(routine.tokenBudget == 40_000)
        try editor.setTokenBudget(-1, of: routine)
        #expect(routine.tokenBudget == 0)
        try editor.setFolders(["/tmp/a", "/tmp/b", "/tmp/a"], of: routine)
        #expect(routine.routinePaths == ["/tmp/a", "/tmp/b"])
        #expect(routine.routineDescription == "For the team")
        try editor.setNotes(" For the team\nEvery Monday ", of: routine)
        #expect(routine.routineDescription == "For the team\nEvery Monday")
        #expect(routine.routinePaths == ["/tmp/a", "/tmp/b"])
        try editor.setNotes("", of: routine)
        #expect(routine.routineDescription.isEmpty)
        routine.skillIDs = ["a-skill"]
        try editor.useSkillsOfWorkspace(routine)
        #expect(routine.skillIDs.isEmpty)
        try editor.setAgent(.asInNewTasks, of: routine)
        #expect(routine.agent == .asInNewTasks)
        #expect(routine.reasoningEffort == nil)

        #expect(routine.updatedAt > .distantPast)
        #expect(!fixture.context.hasChanges)
    }

    @Test("Without a name of its own a routine has the first words of its request")
    func emptyNames() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        try editor(fixture).rename(routine, to: "  ")
        #expect(routine.name == "Write the report")
        #expect(throws: RoutineEditError.noRequest) { try editor(fixture).setRequest("\n", of: routine) }
        #expect(routine.routineInstructions == "Write the report.")
    }

    @Test("What a run is asked: the text of the template while there is one, and else the text of the routine")
    func requestText() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        routine.routineDescription = "For the team"
        routine.conversationContext = "User: write the report"
        #expect(routine.requestText == "Write the report.")
        #expect(!routine.runsATemplate)

        let template = TaskTemplate(name: "Check", mainGoal: "Check {{place}}. Write a summary.", workspace: fixture.workspace)
        fixture.context.insert(template)
        try fixture.context.save()
        routine.templateID = template.id
        routine.templateVariables["place"] = "the north site"
        #expect(routine.requestText == "Check the north site. Write a summary.")
        #expect(routine.runsATemplate)
        try editor(fixture).rename(routine, to: " ")
        #expect(routine.name == "Check the north site")

        // The template is gone: a run takes the text of the routine.
        routine.templateID = UUID()
        #expect(routine.requestText == "Write the report.")
        #expect(!routine.runsATemplate)
    }

    @Test("A new request takes the place of a template, and its skills stay")
    func requestInsteadOfTemplate() throws {
        let fixture = try RoutineFixture()
        let skillID = UUID().uuidString
        let template = TaskTemplate(name: "Report", mainGoal: "The text of the template", workspace: fixture.workspace)
        template.defaultSkillIDs = [skillID]
        fixture.context.insert(template)
        let routine = fixture.routine()
        routine.templateID = template.id
        try editor(fixture).setRequest("My own text", of: routine)
        #expect(routine.templateID == nil)
        #expect(routine.skillIDs == [skillID])
        #expect(routine.effectiveGoal == "My own text")
    }

    @Test("A change that is not saved leaves the routine as it was")
    func failurePutsBack() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        routine.runtimeID = AgentRuntimeID.claudeCode.rawValue
        routine.model = "a-model"
        routine.reasoningEffort = "high"
        routine.routinePaths = ["/tmp/a"]
        routine.skillIDs = ["a-skill"]
        try fixture.context.save()
        func state() -> [String] {
            [
                routine.name, routine.goal, routine.model, routine.runtimeID ?? "", routine.reasoningEffort ?? "",
                routine.templateVariablesJSON, "\(routine.resultMode)", "\(routine.scheduleType)", "\(routine.isEnabled)",
                "\(routine.tokenBudget)", "\(routine.nextFireDate.timeIntervalSinceReferenceDate)",
                "\(routine.updatedAt.timeIntervalSinceReferenceDate)", "\(routine.weeklyDayOfWeek)", "\(routine.dailyHour)",
                "\(routine.skillIDs)"
            ]
        }
        let before = state()
        let editor = brokenEditor(fixture)
        var timing = RoutineTiming(routine)
        timing.every = .week
        timing.weekday = 5
        timing.hour = 17
        let changes: [(String, () throws -> Void)] = [
            ("request", { try editor.setRequest("Other", of: routine) }),
            ("name", { try editor.rename(routine, to: "Other") }),
            ("timing", { try editor.setTiming(timing, of: routine, now: now) }),
            ("answers", { try editor.setAnswers(.newTaskEachTime, of: routine) }),
            ("agent", { try editor.setAgent(.asInNewTasks, of: routine) }),
            ("model", { try editor.setTypedModel("other-model", for: .copilotCLI, of: routine) }),
            ("notes", { try editor.setNotes("Other", of: routine) }),
            ("skills", { try editor.useSkillsOfWorkspace(routine) }),
            ("budget", { try editor.setTokenBudget(7, of: routine) }),
            ("folders", { try editor.setFolders(["/tmp/b"], of: routine) }),
            ("off", { try editor.setOn(false, routine, now: now) })
        ]
        for (name, change) in changes {
            #expect(throws: RoutineEditError.notSaved, "\(name)") { try change() }
            #expect(state() == before, "\(name)")
        }
        #expect(RoutineEditError.notSaved.localizedDescription == "ASTRA could not save the routine. Nothing changed.")
    }

    @Test("In an archived workspace nothing changes")
    func archived() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        fixture.workspace.archivedAt = now
        try fixture.context.save()
        #expect(throws: RoutineEditError.workspaceArchived) { try editor(fixture).rename(routine, to: "Other") }
        #expect(throws: RoutineEditError.workspaceArchived) { try editor(fixture).remove(routine) }
        #expect(routine.name == "Daily report")
    }

    // MARK: - Time

    @Test("A new timing moves the next run")
    func timing() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine(next: day(20))
        var timing = RoutineTiming(routine)
        timing.hour = 15
        timing.minute = 30
        try editor(fixture).setTiming(timing, of: routine, now: now)
        #expect(routine.nextFireDate == Calendar.current.date(from: DateComponents(year: 2027, month: 1, day: 4, hour: 15, minute: 30)))
        #expect(routine.isEnabled)
    }

    @Test("A single run that is over is on again when it gets a time to come")
    func onceAgain() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine("Once", .once, next: day(-1))
        routine.isEnabled = false
        routine.lastFiredAt = day(-1)
        var timing = RoutineTiming(routine)
        #expect(throws: RoutineEditError.noTimeToCome) { try editor(fixture).setOn(true, routine, now: now) }
        #expect(RoutineEditError.noTimeToCome.localizedDescription == "Choose a new day first.")
        #expect(!routine.isEnabled)

        timing.day = day(-2)
        try editor(fixture).setTiming(timing, of: routine, now: now)
        #expect(!routine.isEnabled)
        timing.day = day(2)
        try editor(fixture).setTiming(timing, of: routine, now: now)
        #expect(routine.isEnabled)
        #expect(routine.nextRun(now: now) == day(2))

        // It must not run at once because its new time has passed.
        timing.day = day(-3)
        try editor(fixture).setTiming(timing, of: routine, now: now)
        #expect(!routine.isEnabled)
    }

    @Test("A single run that a person turned off stays off, also when its day has passed", arguments: [false, true])
    func onceTurnedOff(wasTriedBefore: Bool) throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine("Once", .once, next: day(-1))
        routine.isEnabled = false
        // "Run now" before its day is not the run that it waits for.
        if wasTriedBefore { routine.lastFiredAt = day(-2) }
        var timing = RoutineTiming(routine)
        timing.day = day(2)
        try editor(fixture).setTiming(timing, of: routine, now: now)
        #expect(!routine.isEnabled)
        #expect(routine.nextFireDate == day(2))
    }

    @Test("A routine that a person turned off stays off with a new timing")
    func offStaysOff() throws {
        let fixture = try RoutineFixture()
        let once = fixture.routine("Once", .once, next: day(1))
        let daily = fixture.routine(next: day(-1))
        for routine in [once, daily] {
            routine.isEnabled = false
            var timing = RoutineTiming(routine)
            timing.day = day(3)
            timing.hour = 9
            try editor(fixture).setTiming(timing, of: routine, now: now)
            #expect(!routine.isEnabled)
            #expect(routine.nextFireDate > now)
        }
    }

    @Test("Turning it on goes to the next time, and does not run what it missed")
    func turnOn() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine(next: day(-10))
        try editor(fixture).setOn(false, routine, now: now)
        #expect(!routine.isEnabled)
        #expect(routine.nextRun(now: now) == nil)
        try editor(fixture).setOn(true, routine, now: now)
        #expect(routine.isEnabled)
        #expect(routine.nextFireDate > now)
        #expect(routine.nextRun(now: now) == routine.nextFireDate)
    }

    @Test("There is no next run when nothing will start one")
    func nextRun() throws {
        let fixture = try RoutineFixture()
        #expect(fixture.routine("Shared", .once, next: .distantFuture).nextRun(now: now) == nil)
        #expect(fixture.routine("Over", .once, next: day(-1)).nextRun(now: now) == nil)
        let daily = fixture.routine(next: day(1))
        #expect(daily.nextRun(now: now) == day(1))
        // Its time has just come: the clock starts it, and this is the one after.
        daily.nextFireDate = now
        #expect(try #require(daily.nextRun(now: now)) > now)
        fixture.workspace.archivedAt = now
        #expect(daily.nextRun(now: now) == nil)
    }

    // MARK: - Agent

    @Test("A chosen agent is kept with a model it has")
    func agent() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let model = RuntimeModelAvailability.defaultModel(for: .copilotCLI)
        try editor(fixture).setAgent(.fixed(.copilotCLI, model: model), of: routine)
        #expect(routine.agent == .fixed(.copilotCLI, model: model))
        #expect(routine.runtimeID == AgentRuntimeID.copilotCLI.rawValue)
        try editor(fixture).setAgent(.asInNewTasks, of: routine)
        // Imports write a runtime where there was none. It says nothing.
        routine.runtimeID = AgentRuntimeID.claudeCode.rawValue
        #expect(routine.agent == .asInNewTasks)
    }

    @Test("A model that a person types is kept as it is, or refused with a reason")
    func typedModel() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        try editor(fixture).setTypedModel(" a-model-of-tomorrow ", for: .copilotCLI, of: routine)
        #expect(routine.agent == .fixed(.copilotCLI, model: "a-model-of-tomorrow"))

        // One of another agent would be replaced without a word.
        let other = RuntimeModelAvailability.defaultModel(for: .antigravityCLI)
        let refusal = RoutineEditError.unknownModel(other, runtime: AgentRuntimeID.claudeCode.displayName)
        #expect(throws: refusal) { try editor(fixture).setTypedModel(other, for: .claudeCode, of: routine) }
        #expect(routine.agent == .fixed(.copilotCLI, model: "a-model-of-tomorrow"))
        #expect(refusal.localizedDescription.contains(other))
    }

    // MARK: - Skills

    @Test("The skills of the workspace are offered where the runs would get them")
    func skillsOfWorkspace() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        try editor(fixture).setAgent(.asInNewTasks, of: routine)
        #expect(routine.namedSkillIDs.isEmpty)
        #expect(!routine.canUseSkillsOfWorkspace)
        routine.skillIDs = ["its-own"]
        #expect(routine.namedSkillIDs == ["its-own"])
        #expect(routine.canUseSkillsOfWorkspace)

        // Without the list, one with an agent of its own gets no skills at all.
        try editor(fixture).setAgent(
            .fixed(.copilotCLI, model: RuntimeModelAvailability.defaultModel(for: .copilotCLI)), of: routine)
        #expect(!routine.canUseSkillsOfWorkspace)

        // And one with a template gets those of the template.
        try editor(fixture).setAgent(.asInNewTasks, of: routine)
        let template = TaskTemplate(name: "Report", mainGoal: "Report", workspace: fixture.workspace)
        template.defaultSkillIDs = ["of-the-template"]
        fixture.context.insert(template)
        routine.templateID = template.id
        #expect(!routine.canUseSkillsOfWorkspace)
        routine.skillIDs = []
        #expect(routine.namedSkillIDs == ["of-the-template"])
    }

    // MARK: - Remove

    @Test("A removed routine is gone, and its tasks stay")
    func remove() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let other = fixture.routine("Other")
        let task = fixture.run(of: routine, answer: "Done")
        try editor(fixture).remove(routine)
        #expect(fixture.workspace.schedules.filter(\.isLive).map(\.id) == [other.id])
        #expect(try fixture.tasks().map(\.id) == [task.id])
        #expect(throws: RoutineEditError.removed) { try editor(fixture).rename(routine, to: "Late") }
    }

    @Test("A routine that could not be removed is still there and works")
    func removeFails() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let id = routine.id
        fixture.workspace.instructions = "An edit that was not saved yet"
        let editor = RoutineEditor(modelContext: fixture.context, persist: { _, context, fields in
            guard fields["operation"] != "routine_remove" else { throw SaveFailed() }
            try context.save()
        }, defaults: fixture.defaults)
        #expect(throws: RoutineEditError.notSaved) { try editor.remove(routine) }
        let kept = try #require(fixture.workspace.schedules.first { $0.id == id })
        #expect(kept.isLive)
        #expect(fixture.workspace.instructions == "An edit that was not saved yet")
        try editor.rename(kept, to: "Still here")
        let saved = ModelContext(fixture.container)
        #expect(try saved.fetch(FetchDescriptor<TaskSchedule>()).map(\.name) == ["Still here"])
    }
}
