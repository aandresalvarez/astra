import CryptoKit
import Foundation
import Testing
import ASTRACore
@testable import ASTRA
@testable import HostControlToolSupport

/// The GitHub tool's change operations, as far as the tool goes: a call names
/// exactly one change, the tool reads the files it names and asks ASTRA with
/// their digests, and it says to the agent exactly what ASTRA answered. It
/// never sends anything; every outcome here comes from the requester, which
/// stands in for the app.
@Suite("GitHub change operations", .serialized)
struct GitHubChangeOperationTests {
    private static let thread = "PRRT_kwDOExample12"

    // MARK: - What a call names

    @Test("Each operation takes exactly its own fields")
    func eachOperationTakesItsOwnFields() throws {
        let accepted: [[String: Any]] = [
            ["operation": "post_comment", "repository": "octo-org/octo.repo", "number": 12, "text_file": "pr12_comment.md"],
            ["operation": "POST_COMMENT", "repository": "octo-org/octo-repo", "number": "12", "text_file": "note.txt"],
            ["operation": "reply_to_thread", "repository": "o/r", "number": 12, "thread_id": Self.thread, "text_file": "reply.md"],
            ["operation": "resolve_thread", "repository": "o/r", "number": 12, "thread_id": Self.thread],
            ["operation": "edit_pull_request", "repository": "o/r", "number": 12, "title_file": "title.txt"],
            ["operation": "edit_pull_request", "repository": "o/r", "number": 12, "text_file": "body.md"],
            ["operation": "edit_pull_request", "repository": "o/r", "number": 12, "title_file": "title.txt", "text_file": "body.md"],
            ["operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "c.md", "timeout_seconds": 30],
            ["operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "c.md",
             "text_sha256": String(repeating: "a", count: 64)]
        ]
        for arguments in accepted {
            guard case .success = GitHubChangeHostControlOperations.target(from: arguments) else {
                Issue.record("refused \(arguments)")
                continue
            }
        }

        let refused: [[String: Any]] = [
            ["operation": "post_comment", "number": 12, "text_file": "c.md"],
            ["operation": "post_comment", "repository": "o/r", "text_file": "c.md"],
            ["operation": "post_comment", "repository": "o/r", "number": 12],
            ["operation": "post_comment", "repository": "o/r", "number": 0, "text_file": "c.md"],
            ["operation": "post_comment", "repository": "o/r", "number": true, "text_file": "c.md"],
            ["operation": "post_comment", "repository": "o/r", "number": 1.5, "text_file": "c.md"],
            ["operation": "post_comment", "repository": "github.com/o/r", "number": 12, "text_file": "c.md"],
            ["operation": "post_comment", "repository": "o/..", "number": 12, "text_file": "c.md"],
            ["operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "../c.md"],
            ["operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "/tmp/c.md"],
            ["operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "c.json"],
            ["operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "c.md", "thread_id": Self.thread],
            ["operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "c.md", "title_file": "t.txt"],
            ["operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "c.md", "body": "hello"],
            ["operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "c.md", "arguments": ["pr", "view"]],
            ["operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "c.md", "text_sha256": "abc"],
            ["operation": "resolve_thread", "repository": "o/r", "number": 12, "thread_id": Self.thread,
             "text_sha256": String(repeating: "a", count: 64)],
            ["operation": "reply_to_thread", "repository": "o/r", "number": 12, "text_file": "reply.md"],
            ["operation": "reply_to_thread", "repository": "o/r", "number": 12, "thread_id": "a b", "text_file": "reply.md"],
            ["operation": "resolve_thread", "repository": "o/r", "number": 12, "thread_id": Self.thread, "text_file": "reply.md"],
            ["operation": "resolve_thread", "repository": "o/r", "number": 12],
            ["operation": "edit_pull_request", "repository": "o/r", "number": 12],
            ["operation": "merge_pull_request", "repository": "o/r", "number": 12]
        ]
        for arguments in refused {
            guard case .failure = GitHubChangeHostControlOperations.target(from: arguments) else {
                Issue.record("accepted \(arguments)")
                continue
            }
        }
    }

    @Test("The relay spelling and the tool arguments name the same change")
    func relaySpellingMatchesToolArguments() throws {
        let digest = String(repeating: "b", count: 64)
        let request = GitHubChangeRequest(
            change: .threadReply, repository: "octo-org/octo-repo", number: 12, threadID: Self.thread,
            text: .init(fileName: "reply.md", contentDigest: digest), title: nil
        )
        let command = GitHubChangeHostControlOperations.relayCommand(for: request)
        #expect(command == "astra-host-control github --operation reply-to-thread --repository octo-org/octo-repo "
            + "--number 12 --thread-id \(Self.thread) --text-file reply.md --text-sha256 \(digest)")

        // GitHub reads a repository's name without regard to case, so the
        // same change spelled `Octo-Org/Octo-Repo` is the same command.
        #expect(GitHubChangeHostControlOperations.relayCommand(for: GitHubChangeRequest(
            change: .threadReply, repository: "Octo-Org/Octo-Repo", number: 12, threadID: Self.thread,
            text: request.text, title: nil
        )) == command)

        let words = command.split(separator: " ").map(String.init)
        let arguments = try #require(GitHubChangeHostControlOperations.arguments(fromCLI: Array(words.dropFirst(2))))
        #expect(arguments["operation"] as? String == "reply_to_thread")
        #expect(arguments["number"] as? Int == 12)
        #expect(arguments["thread_id"] as? String == Self.thread)
        #expect(arguments["text_sha256"] as? String == digest)

        let both = [command, command.replacingOccurrences(of: "reply.md", with: "other.md")]
            .joined(separator: GitHubChangeHostControlOperations.commandSeparator)
        #expect(GitHubChangeHostControlOperations.targets(inCommand: both)?.map(\.textFileName) == ["reply.md", "other.md"])
        // A command without the digests names a change, not its text, so it is
        // not one the user can be asked about.
        #expect(GitHubChangeHostControlOperations.targets(
            inCommand: "astra-host-control github --operation post-comment --repository o/r --number 12 --text-file c.md"
        ) == nil)
        #expect(GitHubChangeHostControlOperations.targets(inCommand: command + " && env") == nil)
    }

    @Test("The CLI relay allows exactly one well-formed change")
    func relayAllowsOneWellFormedChange() {
        let allowed = [
            "astra-host-control github --operation post-comment --repository o/r --number 12 --text-file c.md",
            "astra-host-control github --operation reply-to-thread --repository o/r --number 12 --thread-id \(Self.thread) --text-file r.md",
            "astra-host-control github --operation resolve-thread --repository o/r --number 12 --thread-id \(Self.thread)",
            "astra-host-control github --operation edit-pull-request --repository o/r --number 12 --title-file t.txt --text-file b.md",
            "astra-host-control github --operation post-comment --text-file c.md --number 12 --repository o/r"
        ]
        for command in allowed {
            #expect(HostControlCLIRelayPolicy.allows(command), "\(command)")
            #expect(HostControlCLIRelayPolicy.isTypedExternalAction(command), "\(command)")
            // ASTRA records the change from its receipt; the agent's command
            // is not recorded a second time as something it ran itself.
            #expect(AgentExternalActionObserver.recordedAction(in: command) == nil, "\(command)")
        }
        let refused = [
            "astra-host-control github --operation post-comment --repository o/r --number 12",
            "astra-host-control github --operation post-comment --repository o/r --number 12 --text-file ../c.md",
            "astra-host-control github --operation post-comment --repository o/r --number 12 --text-file c.md --body hello",
            "astra-host-control github --operation post-comment --repository o/r --number 12 --text-file c.md --text-file d.md",
            "astra-host-control github --operation post-comment --repository o/r --number 12 --text-file c.md extra",
            "astra-host-control github --operation post-comment --repository o/r --number 12 --text-file c.md && env",
            "astra-host-control github --operation post-comment --repository o/r --number 12 --text-file $(cat x)",
            "astra-host-control github --operation merge --repository o/r --number 12",
            "astra-host-control jira --operation post-comment --repository o/r --number 12 --text-file c.md"
        ]
        for command in refused {
            #expect(!HostControlCLIRelayPolicy.allows(command), "\(command)")
        }
        // The operation comes first, as the binary reads it. Anything else
        // after `github` is a `gh` command, which the read policy judges and
        // refuses: it is not a request for a change.
        let reordered = "astra-host-control github --number 12 --operation post-comment --text-file c.md --repository o/r"
        #expect(!HostControlCLIRelayPolicy.isTypedExternalAction(reordered))
        #expect(GitHubChangeHostControlOperations.targets(inCommand: reordered + " --text-sha256 " + String(repeating: "a", count: 64)) == nil)
    }

    /// The runtime guard stops a host tool call whose input keys are outside
    /// its schema, so a change the tool accepts but the guard does not is a
    /// change the agent is told exists and then stopped for.
    @Test("The runtime guard admits a change's input keys")
    func runtimeGuardAdmitsChangeKeys() throws {
        let descriptor = try #require(HostControlPlaneMCPProjection.runtimeSupportToolDescriptors(
            for: .claudeCode, tools: ["github"]
        ).first)
        for key in ["operation"] + GitHubChangeHostControlOperations.inputKeys {
            #expect(descriptor.allowedInputKeys.contains(key), "\(key)")
            #expect(!descriptor.deniedInputKeys.contains(key), "\(key)")
        }
        #expect(!descriptor.allowedInputKeys.contains("body"))
        #expect(!descriptor.allowedInputKeys.contains("text"))
    }

    // MARK: - What the tool asks ASTRA, and what it tells the agent

    @Test("A change asks ASTRA with the names and digests of the files it read")
    func changeAsksWithNamesAndDigests() throws {
        let folder = try temporaryTaskFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let text = Data("Thanks, fixed in the last commit.\n".utf8)
        let title = Data("Fix the build\n".utf8)
        try text.write(to: URL(fileURLWithPath: folder).appendingPathComponent("body.md"))
        try title.write(to: URL(fileURLWithPath: folder).appendingPathComponent("title.txt"))
        let requester = ChangeRequester(outcome: .performed(BrokeredExternalActionReceipt(
            identifier: nil, url: "https://github.com/o/r/pull/12"
        )))

        let object = try call(server(folder, requester: requester), arguments: [
            "operation": "edit_pull_request", "repository": "o/r", "number": 12,
            "title_file": "title.txt", "text_file": "body.md"
        ])
        let reply = try resultText(object)

        let request = try #require(requester.requests.first)
        #expect(request == GitHubChangeRequest(
            change: .pullRequestEdit, repository: "o/r", number: 12, threadID: nil,
            text: .init(fileName: "body.md", contentDigest: Self.digest(text)),
            title: .init(fileName: "title.txt", contentDigest: Self.digest(title))
        ))
        #expect(try isError(object) == false)
        #expect(reply.contains("changed: true"))
        #expect(reply.contains("url: https://github.com/o/r/pull/12"))
        // The text itself is never echoed: the reply names the files.
        #expect(!reply.contains("Thanks, fixed"))
    }

    @Test("The reply says what ASTRA answered, and only that")
    func replySaysWhatASTRAAnswered() throws {
        let folder = try temporaryTaskFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try Data("Looks good.".utf8).write(to: URL(fileURLWithPath: folder).appendingPathComponent("c.md"))
        let arguments: [String: Any] = ["operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "c.md"]

        let waiting = try call(server(folder, requester: ChangeRequester(outcome: .awaitingReview)), arguments: arguments)
        #expect(try isError(waiting) == false)
        #expect(try resultText(waiting).contains("changed: false"))
        #expect(try resultText(waiting).contains("asks the user to allow this change when your turn ends"))
        #expect(try resultText(waiting).contains("make these same calls again"))

        // No app behind the tool: nobody would be asked, so it is a refusal.
        let alone = try call(server(folder, requester: nil), arguments: arguments)
        #expect(try isError(alone))
        #expect(try resultText(alone).contains("changed: false"))
        #expect(try resultText(alone).contains("not attached to this run"))

        let refused = try call(
            server(folder, requester: ChangeRequester(outcome: .refused(message: "gh: Not Found (HTTP 404)"))),
            arguments: arguments
        )
        #expect(try isError(refused))
        #expect(try resultText(refused).contains("changed: false"))
        #expect(try resultText(refused).contains("error: gh: Not Found (HTTP 404)"))

        let uncertain = try call(
            server(folder, requester: ChangeRequester(outcome: .uncertain(message: "No answer."))), arguments: arguments
        )
        #expect(try isError(uncertain))
        #expect(try resultText(uncertain).contains("changed: unknown"))
        #expect(try resultText(uncertain).contains("read the pull request or issue"))
    }

    @Test("A call that cannot name its text asks ASTRA for nothing")
    func unreadableTextAsksForNothing() throws {
        let folder = try temporaryTaskFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let outside = try temporaryTaskFolder()
        defer { try? FileManager.default.removeItem(atPath: outside) }
        try Data("secret".utf8).write(to: URL(fileURLWithPath: outside).appendingPathComponent("secret.md"))
        try FileManager.default.createSymbolicLink(
            atPath: URL(fileURLWithPath: folder).appendingPathComponent("link.md").path,
            withDestinationPath: URL(fileURLWithPath: outside).appendingPathComponent("secret.md").path
        )
        try Data("Now different.".utf8).write(to: URL(fileURLWithPath: folder).appendingPathComponent("c.md"))
        let requester = ChangeRequester(outcome: .performed(BrokeredExternalActionReceipt(identifier: nil, url: nil)))
        let broker = server(folder, requester: requester)

        for arguments: [String: Any] in [
            ["operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "missing.md"],
            ["operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "link.md"],
            ["operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "c.md",
             "text_sha256": Self.digest(Data("What it held before.".utf8))],
            ["operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "c.md", "arguments": ["pr", "view", "12"]],
            ["operation": "close_issue", "repository": "o/r", "number": 12]
        ] {
            let object = try call(broker, arguments: arguments)
            #expect(object["error"] != nil, "\(arguments)")
        }
        #expect(requester.requests.isEmpty)

        // The same digest, when it does match, is the same request.
        let matching = try call(broker, arguments: [
            "operation": "post_comment", "repository": "o/r", "number": 12, "text_file": "c.md",
            "text_sha256": Self.digest(Data("Now different.".utf8))
        ])
        #expect(try resultText(matching).contains("changed: true"))
        #expect(requester.requests.count == 1)
    }

    @Test("The github tool's schema offers the change operations")
    func schemaOffersChangeOperations() throws {
        let folder = try temporaryTaskFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let response = try #require(server(folder, requester: nil).handleLine(
            #"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}"#
        ))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
        let tools = try #require((object["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let github = try #require(tools.first { $0["name"] as? String == "github" })
        let input = try #require(github["inputSchema"] as? [String: Any])
        let properties = try #require(input["properties"] as? [String: Any])
        let operations = try #require((properties["operation"] as? [String: Any])?["enum"] as? [String])
        #expect(operations == ["post_review", "post_comment", "reply_to_thread", "resolve_thread", "edit_pull_request"])
        for key in GitHubChangeHostControlOperations.inputKeys {
            #expect(properties[key] != nil, "\(key)")
        }
        #expect(input["additionalProperties"] as? Bool == false)
        #expect((github["description"] as? String)?.contains("post_comment") == true)
    }

    // MARK: - Fixtures

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func temporaryTaskFolder() throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-github-change-tool-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath().path
    }

    private func server(_ taskFolder: String, requester: ChangeRequester?) -> HostControlMCPServer {
        HostControlMCPServer(
            configuration: HostControlToolConfiguration(
                taskFolder: taskFolder, runID: "run-1", connectorsJSON: #"{"connectors":[]}"#, environment: [:]
            ),
            externalActionRequester: requester
        )
    }

    private func call(_ server: HostControlMCPServer, arguments: [String: Any]) throws -> [String: Any] {
        let request: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "github", "arguments": arguments]
        ]
        let data = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
        let line = try #require(String(data: data, encoding: .utf8))
        let response = try #require(server.handleLine(line))
        return try #require(try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
    }

    private func resultText(_ object: [String: Any]) throws -> String {
        let result = try #require(object["result"] as? [String: Any])
        let content = try #require(result["content"] as? [[String: Any]])
        return try #require(content.first?["text"] as? String)
    }

    private func isError(_ object: [String: Any]) throws -> Bool {
        try #require((object["result"] as? [String: Any])?["isError"] as? Bool)
    }
}

private final class ChangeRequester: BrokeredExternalActionRequesting, @unchecked Sendable {
    private let lock = NSLock()
    private let outcome: BrokeredExternalActionOutcome
    private var received: [GitHubChangeRequest] = []

    init(outcome: BrokeredExternalActionOutcome) {
        self.outcome = outcome
    }

    var requests: [GitHubChangeRequest] { lock.withLock { received } }

    func sendStagedConnectorMutation(_: StagedConnectorMutationRequest) -> BrokeredExternalActionOutcome { .awaitingReview }
    func postGitHubReview(_: GitHubReviewPostRequest) -> BrokeredExternalActionOutcome { .awaitingReview }
    func makeGitHubChange(_ request: GitHubChangeRequest) -> BrokeredExternalActionOutcome {
        lock.withLock { received.append(request) }
        return outcome
    }
}
