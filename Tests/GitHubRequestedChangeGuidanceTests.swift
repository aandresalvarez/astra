import Foundation
import Testing
@testable import ASTRA

/// The GitHub skill tells the agent to make a change the user asked for with
/// the run's own `git` and `gh`, instead of handing back text to paste. That
/// holds only while every command the skill names is one ASTRA asks about in
/// Ask and records in Auto (`ExternalActionPolicy`'s `agentCommand`), so the
/// commands are read out of the shipped text and put through both readings.
@Suite("GitHub requested change guidance")
struct GitHubRequestedChangeGuidanceTests {
    private static let sectionTitle = "CHANGES THE USER ASKED FOR"

    private static func skillText() throws -> String {
        let package = try #require(PluginCatalog.builtInPackages.first { $0.id == "github-workflow" })
        return try #require(package.skills.first).behaviorInstructions
    }

    /// The backticked `git …` and `gh …` commands of the section, with the
    /// placeholders an agent fills in replaced by plausible values.
    private static func namedCommands() throws -> [String] {
        let text = try skillText()
        let start = try #require(text.range(of: sectionTitle + "\n"))
        let end = try #require(text.range(of: "\nRULES\n", range: start.upperBound..<text.endIndex))
        let pieces = text[start.upperBound..<end.lowerBound].components(separatedBy: "`")
        return pieces.enumerated()
            .filter { $0.offset % 2 == 1 && ($0.element.hasPrefix("git ") || $0.element.hasPrefix("gh ")) }
            .map { piece in
                piece.element
                    .replacingOccurrences(of: "NUMBER", with: "12")
                    .replacingOccurrences(of: "THREAD_ID", with: "PRRT_kwDOexample")
                    .replacingOccurrences(of: "TITLE", with: "'Fix the build'")
                    .replacingOccurrences(of: "FILE", with: "reply.md")
            }
    }

    @Test("The skill tells the agent to make the requested change, not to draft it")
    func skillSaysToMakeTheChange() throws {
        let text = try Self.skillText()

        #expect(text.contains(Self.sectionTitle))
        #expect(text.contains("Hand back text to paste only when they asked for a draft."))
        #expect(text.contains("in Ask it asks the user before the command runs, and in Auto the command runs and the chat records it"))
        #expect(text.contains("Make only the change that was asked, once"))
        // The sentence that limited the agent's own `gh` to pushes and draft
        // pull requests, which is why a requested comment came back as a draft.
        #expect(!text.contains("draft-PR workflow"))
        // Reads stay on the broker and a review stays on the review file.
        #expect(text.contains("The broker is always read-only"))
        #expect(text.contains(HostControlPlanePromptGuidance.reviewPostingMarker))
        #expect(text.contains("ASTRA Ask-mode pull request workflow"))
        // The broker's limit on `api` must not read as a ban on the GraphQL
        // commands the section tells the agent to run in its own shell.
        #expect(text.contains("raw `api` calls through the broker are limited"))
        #expect(text.contains("That limit is the broker's"))
    }

    @Test("Every command the skill names asks in Ask and is recorded in Auto")
    func namedCommandsAreExternalActions() throws {
        let commands = try Self.namedCommands()
        // A reworded command must not drop out of this check unnoticed.
        #expect(commands.count == 8, "\(commands)")

        for command in commands {
            #expect(!LocalShellCommands.isLocal(command), "Ask would not ask before: \(command)")
            #expect(AgentExternalActionObserver.recordedAction(in: command) != nil, "Auto would not record: \(command)")
        }
    }

    @Test("The named commands are recorded as the change they make")
    func namedCommandsCarryTheirTitle() throws {
        let commands = try Self.namedCommands()
        let actions = commands.map(AgentExternalActionObserver.recordedAction(in:))

        #expect(actions.contains(.push))
        for verb in ["create", "comment", "edit", "ready"] {
            #expect(actions.contains(.pullRequest(verb: verb)), "\(verb)")
        }
        #expect(actions.contains(.issue(verb: "comment")))
        // The review-thread reply and resolve are GraphQL mutations.
        #expect(actions.filter { $0 == .api(method: "POST") }.count == 2)
    }

    @Test("The staged-writes contract keeps its dead end to connectors")
    func contractIsScopedToConnectors() {
        for relay in [false, true] {
            let contract = HostControlPlanePromptGuidance.mutationUnderReviewContract(usesHostControlCLIRelay: relay)
            #expect(contract.contains(HostControlPlanePromptGuidance.stagedWritesMarker))
            #expect(contract.contains("If the connector has no propose operation for what you were asked to change"))
            #expect(contract.hasSuffix(HostControlPlanePromptGuidance.connectorScopeMarker))
        }
        #expect(HostControlPlanePromptGuidance.connectorScopeMarker.contains("does not cover a Git or GitHub change the user asked for"))
    }
}
