import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

@Suite("What a run of a routine uses")
@MainActor
struct RoutineRunAgentTests {
    private func setNewTasks(_ runtime: AgentRuntimeID, in fixture: RoutineFixture) -> String {
        let model = RuntimeModelAvailability.defaultModel(for: runtime)
        fixture.defaults.set(runtime.rawValue, forKey: AppStorageKeys.defaultRuntimeID)
        fixture.defaults.set(model, forKey: AppStorageKeys.defaultModel)
        return model
    }

    /// The task that a run makes. Nothing is started.
    private func task(of routine: TaskSchedule, in fixture: RoutineFixture) async throws -> AgentTask {
        TaskScheduler(defaults: fixture.defaults)
            .fireSchedule(routine, modelContext: fixture.context, taskQueue: fixture.queue)
        await fixture.finish()
        return try #require(try fixture.tasks().last { $0.originScheduleID == routine.id })
    }

    @Test("As in new tasks: the agent of the day of the run, not of the day it was made")
    func followsTheSettings() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        try RoutineEditor(modelContext: fixture.context, persist: { _, _, _ in }, defaults: fixture.defaults)
            .setAgent(.asInNewTasks, of: routine)

        let claude = setNewTasks(.claudeCode, in: fixture)
        #expect(RoutineRunAgent(for: routine, defaults: fixture.defaults).runtime == .claudeCode)
        #expect(RoutineRunAgent(for: routine, defaults: fixture.defaults).model == claude)
        let copilot = setNewTasks(.copilotCLI, in: fixture)
        #expect(RoutineRunAgent(for: routine, defaults: fixture.defaults).runtime == .copilotCLI)
        #expect(RoutineRunAgent(for: routine, defaults: fixture.defaults).model == copilot)
        #expect(routine.agent == .asInNewTasks)
    }

    @Test("The task of a run has that agent, and never an empty model")
    func taskHasTheAgent() async throws {
        let fixture = try RoutineFixture()
        let model = setNewTasks(.copilotCLI, in: fixture)
        let routine = fixture.routine()
        routine.model = ""
        routine.runtimeID = AgentRuntimeID.claudeCode.rawValue
        let task = try await task(of: routine, in: fixture)
        #expect(task.resolvedRuntimeID == .copilotCLI)
        #expect(task.model == model)
        #expect(!task.model.isEmpty)
    }

    @Test("A routine with an agent of its own keeps it")
    func keepsItsOwn() async throws {
        let fixture = try RoutineFixture()
        _ = setNewTasks(.copilotCLI, in: fixture)
        let routine = fixture.routine()
        routine.runtimeID = AgentRuntimeID.claudeCode.rawValue
        routine.model = "claude-sonnet-4-6"
        routine.reasoningEffort = "high"
        let task = try await task(of: routine, in: fixture)
        #expect(task.resolvedRuntimeID == .claudeCode)
        #expect(task.model == "claude-sonnet-4-6")
        #expect(task.reasoningEffort == "high")
    }

    @Test("What an older routine says still reaches its runs")
    func otherFields() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        routine.routineDescription = "For the team"
        routine.routinePaths = ["/tmp/reports"]
        routine.conversationContext = "User: write the report"
        routine.tokenBudget = 12_000
        let task = try await task(of: routine, in: fixture)
        for text in ["Write the report.", "For the team", "User: write the report"] {
            #expect(task.goal.contains(text), "\(text)")
        }
        #expect(task.inputs == ["/tmp/reports"])
        #expect(task.tokenBudget == 12_000)
    }

    @Test("A run of a template is asked what the page shows")
    func templateText() async throws {
        let fixture = try RoutineFixture()
        let template = TaskTemplate(name: "Check", mainGoal: "Check {{place}}.", workspace: fixture.workspace)
        fixture.context.insert(template)
        let routine = fixture.routine()
        routine.conversationContext = "User: write the report"
        routine.templateID = template.id
        routine.templateVariables["place"] = "the north site"
        let task = try await task(of: routine, in: fixture)
        #expect(task.goal == "Check the north site.")
        #expect(task.goal == routine.requestText)
    }

    // MARK: - Skills

    private func skill(_ name: String, in fixture: RoutineFixture) -> Skill {
        let skill = Skill(name: name, skillDescription: "Writes \(name.lowercased())", allowedTools: ["Read"])
        skill.workspace = fixture.workspace
        fixture.context.insert(skill)
        return skill
    }

    @Test("As in new tasks: a run gets the skills that a new task with its text would get")
    func skillsOfTheText() async throws {
        let fixture = try RoutineFixture()
        let notes = skill("Release notes", in: fixture)
        let asks = fixture.routine("Asks", goal: "Use Release notes for this run")
        let silent = fixture.routine("Silent", goal: "Summarize yesterday's standup")
        for routine in [asks, silent] { routine.model = "" }
        #expect(try await task(of: asks, in: fixture).skills.map(\.id) == [notes.id])
        #expect(try await task(of: silent, in: fixture).skills.isEmpty)
    }

    @Test("A routine with an agent of its own and no choice of skills still gets none")
    func noSkillsForOlderRoutines() async throws {
        let fixture = try RoutineFixture()
        _ = skill("Release notes", in: fixture)
        let routine = fixture.routine(goal: "Use Release notes for this run")
        guard case .fixed = routine.agent else { Issue.record("It has an agent of its own"); return }
        #expect(try await task(of: routine, in: fixture).skills.isEmpty)
    }

    @Test("Skills that a routine names are the ones it gets")
    func chosenSkills() async throws {
        let fixture = try RoutineFixture()
        let chosen = skill("Style guide", in: fixture)
        _ = skill("Release notes", in: fixture)
        let routine = fixture.routine(goal: "Use Release notes for this run")
        routine.skillIDs = [chosen.id.uuidString]
        #expect(try await task(of: routine, in: fixture).skills.map(\.id) == [chosen.id])
    }

    @Test("Without its own skills a run gets the ones of the workspace again")
    func skillsOfTheWorkspaceAgain() async throws {
        let fixture = try RoutineFixture()
        let chosen = skill("Style guide", in: fixture)
        let notes = skill("Release notes", in: fixture)
        let routine = fixture.routine(goal: "Use Release notes for this run")
        routine.model = ""
        routine.skillIDs = [chosen.id.uuidString]
        #expect(routine.canUseSkillsOfWorkspace)
        try RoutineEditor(modelContext: fixture.context, persist: { _, _, _ in }, defaults: fixture.defaults)
            .useSkillsOfWorkspace(routine)
        #expect(try await task(of: routine, in: fixture).skills.map(\.id) == [notes.id])
    }
}
