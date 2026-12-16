import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
import ASTRACore

/// The conversation shows an agent's messages as text and its tool calls as a
/// count, so the prompt has to ask for messages a reader can follow. These pin
/// that every prompt ASTRA builds carries both halves of that request.
@Suite("Agent response contract")
@MainActor
struct AgentResponseContractTests {
    @Test("The first prompt asks for updates and for an answer that starts with the result")
    func initialPromptCarriesTheContract() throws {
        let (container, task) = try makeTask()

        let prompt = withExtendedLifetime(container) {
            AgentRuntimeWorker.scenarioWorker().buildPrompt(for: task)
        }

        try expectContract(in: prompt)
    }

    @Test("A rebuilt follow-up prompt carries the same contract")
    func followUpPromptCarriesTheContract() throws {
        let (container, task) = try makeTask()

        let prompt = withExtendedLifetime(container) {
            AgentPromptBuilder.buildFreshFollowUpPrompt(message: "Continue", task: task)
        }

        try expectContract(in: prompt)
    }

    @Test("The contract says what the conversation shows and what it leaves out")
    func contractMatchesWhatTheConversationShows() {
        let updates = AgentResponseContract.progressUpdates
        let answer = AgentResponseContract.finalAnswer

        // The thread counts tool calls and leaves a bare acknowledgement out;
        // the agent is told both.
        #expect(updates.contains("only as a count"))
        #expect(updates.contains("only acknowledges a tool result"))
        #expect(updates.contains("not ASTRA_EVENT markers"))
        #expect(answer.contains("start with the result"))
        #expect(answer.contains("what is not done or not checked"))
        for section in [updates, answer] {
            #expect(section.contains("in the language the person writes in"))
            #expect(!section.contains("ASTRA_EVENT {"), "markers belong to the run protocol section")
        }
    }

    private func expectContract(in prompt: String) throws {
        let updates = try #require(prompt.range(of: AgentResponseContract.progressUpdates))
        let answer = try #require(prompt.range(of: AgentResponseContract.finalAnswer))
        let protocolSection = try #require(prompt.range(of: "Astra Run Protocol v1:"))
        #expect(updates.upperBound <= answer.lowerBound)
        #expect(answer.upperBound <= protocolSection.lowerBound, "the complete marker is described after the answer it summarizes")
    }

    private func makeTask() throws -> (ModelContainer, AgentTask) {
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let workspace = Workspace(name: "Test", primaryPath: "/tmp/prompt-response-contract")
        context.insert(workspace)
        let task = AgentTask(title: "T", goal: "G", workspace: workspace)
        context.insert(task)
        try context.save()
        return (container, task)
    }
}
