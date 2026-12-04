import Foundation
import Testing
@testable import ASTRA
@testable import HostControlToolSupport

/// The GitHub skill tells the agent to make a change the user asked for,
/// instead of handing back text to paste: a comment, a thread reply or
/// resolution and a pull request's title or description through the GitHub
/// tool's operations, and a push or a new pull request with the run's own
/// `git` and `gh`. That holds only while every call the skill spells is one
/// the tool accepts, and every command it names is one ASTRA asks about in Ask
/// and records in Auto (`ExternalActionPolicy`'s `agentCommand`), so both are
/// read out of the shipped text and checked.
@Suite("GitHub requested change guidance")
struct GitHubRequestedChangeGuidanceTests {
    private static let sectionTitle = "CHANGES THE USER ASKED FOR"

    private static func skillText() throws -> String {
        let package = try #require(PluginCatalog.builtInPackages.first { $0.id == "github-workflow" })
        return try #require(package.skills.first).behaviorInstructions
    }

    /// The backticked pieces of the section that start with one of `prefixes`,
    /// with the placeholders an agent fills in replaced by plausible values.
    private static func backticked(startingWith prefixes: [String]) throws -> [String] {
        let text = try skillText()
        let start = try #require(text.range(of: sectionTitle + "\n"))
        let end = try #require(text.range(of: "\nRULES\n", range: start.upperBound..<text.endIndex))
        let pieces = text[start.upperBound..<end.lowerBound].components(separatedBy: "`")
        return pieces.enumerated()
            .filter { piece in piece.offset % 2 == 1 && prefixes.contains { piece.element.hasPrefix($0) } }
            .map { piece in
                piece.element
                    .replacingOccurrences(of: "OWNER/REPO", with: "octo-org/octo-repo")
                    .replacingOccurrences(of: "NUMBER", with: "12")
                    .replacingOccurrences(of: "THREAD_ID", with: "PRRT_kwDOexample")
                    .replacingOccurrences(of: "TITLE_FILE", with: "title.txt")
                    .replacingOccurrences(of: "TITLE", with: "'Fix the build'")
                    .replacingOccurrences(of: "FILE", with: "reply.md")
            }
    }

    /// The `git …` and `gh …` commands the section tells the agent to run itself.
    private static func namedCommands() throws -> [String] {
        try backticked(startingWith: ["git ", "gh "])
    }

    @Test("The skill tells the agent to make the requested change, not to draft it")
    func skillSaysToMakeTheChange() throws {
        let text = try Self.skillText()

        #expect(text.contains(Self.sectionTitle))
        #expect(text.contains("Hand back text to paste only when they asked for a draft."))
        #expect(text.contains("in Ask it asks the user before the command runs, and in Auto the command runs and the chat records it"))
        #expect(text.contains("are made by ASTRA through the host-control GitHub tool, not by a `gh` command"))
        #expect(text.contains("means the task's permission level asks first"))
        #expect(text.contains("Make only the change that was asked, once"))
        // The sentence that limited the agent's own `gh` to pushes and draft
        // pull requests, which is why a requested comment came back as a draft.
        #expect(!text.contains("draft-PR workflow"))
        // A `gh` command through the tool still only reads, and a review stays
        // on the review file.
        #expect(text.contains("A `gh` command through that route only reads"))
        #expect(text.contains("A `gh` command through host control is read-only."))
        #expect(text.contains(HostControlPlanePromptGuidance.reviewPostingMarker))
        #expect(text.contains("ASTRA Ask-mode pull request workflow"))
        #expect(text.contains("raw `api` calls through the broker are limited"))
        // The skill no longer sends the agent to its own `gh` for a comment or
        // a thread: those commands asked once each, and a run without a shell
        // could not make the change at all.
        #expect(!text.contains("gh pr comment"))
        #expect(!text.contains("gh api graphql"))
    }

    @Test("Every tool call the skill spells is a change the tool accepts, in both spellings")
    func spelledCallsAreWellFormed() throws {
        let calls = try Self.backticked(startingWith: ["{\"operation\""])
        let relays = try Self.backticked(startingWith: ["astra-host-control github --operation "])
        #expect(calls.count == 4, "\(calls)")
        #expect(relays.count == 4, "\(relays)")

        var named: [GitHubChangeHostControlOperations.Target] = []
        for call in calls {
            let arguments = try #require(try JSONSerialization.jsonObject(with: Data(call.utf8)) as? [String: Any])
            guard case .success(let target) = GitHubChangeHostControlOperations.target(from: arguments) else {
                Issue.record("the tool refuses \(call)")
                continue
            }
            named.append(target)
        }
        #expect(Set(named.map(\.change)) == Set(GitHubChangeRequest.Change.allCases))

        // Each relay line names the same change as the call beside it, and is
        // a command the shell policy lets a CLI-relay runtime run.
        for (relay, target) in zip(relays, named) {
            #expect(HostControlCLIRelayPolicy.allows(relay), "\(relay)")
            let words = relay.split(separator: " ").map(String.init)
            let arguments = try #require(GitHubChangeHostControlOperations.arguments(fromCLI: Array(words.dropFirst(2))))
            guard case .success(let spelled) = GitHubChangeHostControlOperations.target(from: arguments) else {
                Issue.record("the relay refuses \(relay)")
                continue
            }
            #expect(spelled == target, "\(relay)")
        }
    }

    @Test("Every command the skill names asks in Ask and is recorded in Auto")
    func namedCommandsAreExternalActions() throws {
        let commands = try Self.namedCommands()
        // A reworded command must not drop out of this check unnoticed.
        #expect(commands.count == 4, "\(commands)")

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
        for verb in ["create", "ready"] {
            #expect(actions.contains(.pullRequest(verb: verb)), "\(verb)")
        }
        #expect(actions.contains(.issue(verb: "create")))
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
