import CryptoKit
import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
@testable import HostControlToolSupport

/// A GitHub change the agent asks the GitHub tool for, on the app's side. Auto
/// makes it at once and records it. A level that asks makes nothing until the
/// user allows a permission card that names the exact change, text included;
/// then the continuation run's repeat of the same call is what makes it.
@Suite("GitHub changes made when asked", .serialized)
@MainActor
struct GitHubChangeServiceTests {
    private static let thread = "PRRT_kwDOExample12"

    // MARK: - Auto

    @Test("Auto posts the comment at once, with the file's text, and records it")
    func autoPostsTheComment() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        let request = try fixture.comment("Thanks, fixed in the last commit.\n")

        let outcome = await fixture.handler(level: .autonomous, cli: cli).makeGitHubChange(request)

        #expect(outcome == .performed(BrokeredExternalActionReceipt(
            identifier: nil, url: "https://github.com/example/repo/pull/12#issuecomment-7"
        )))
        let calls = await cli.argumentLists()
        #expect(calls.count == 1)
        #expect(Array(calls[0].prefix(6)) == [
            "api", "repos/example/repo/issues/12/comments", "--hostname", "github.com", "--method", "POST"
        ])
        #expect(await cli.inputs() == [["body": "Thanks, fixed in the last commit."]])
        #expect(fixture.eventTypes == [GitHubChangeEventTypes.dispatched, GitHubChangeEventTypes.receipt])

        let shown = try #require(fixture.shownRecords.first)
        #expect(shown.kind == .githubComment)
        #expect(shown.title == "Commented on pull request #12")
        #expect(shown.destination == "example/repo")
        #expect(shown.url?.absoluteString == "https://github.com/example/repo/pull/12#issuecomment-7")
        #expect(shown.authorization == .autoPolicy)
        // Auto asked nothing.
        #expect(!TaskRuntimePermissionOpenRequestStore.hasOpenRequest(for: fixture.task))
    }

    @Test("A reply lands in the thread only when the thread is on the pull request named")
    func replyChecksTheThread() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        let request = try fixture.reply("Done.")

        let outcome = await fixture.handler(level: .autonomous, cli: cli).makeGitHubChange(request)

        #expect(outcome == .performed(BrokeredExternalActionReceipt(
            identifier: nil, url: "https://github.com/example/repo/pull/12#discussion_r99"
        )))
        let inputs = await cli.inputs()
        #expect(inputs.count == 2)
        #expect(inputs[0]["query"]?.hasPrefix("query") == true)
        #expect(inputs[1]["query"] == GitHubChangeService.replyMutation)
        #expect(inputs[1]["variables.thread"] == Self.thread)
        #expect(inputs[1]["variables.body"] == "Done.")
        #expect(fixture.shownRecords.first?.title == "Replied in a review thread on pull request #12")

        // The same thread id, named for another pull request: nothing is sent.
        let elsewhere = try Fixture()
        let other = FakeCLI(threadNumber: 13)
        let refused = await elsewhere.handler(level: .autonomous, cli: other)
            .makeGitHubChange(try elsewhere.reply("Done."))
        guard case .refused(let message) = refused else {
            Issue.record("\(refused)")
            return
        }
        // GitHub's own spelling of the repository, compared without regard to case.
        #expect(message.contains("belongs to Example/Repo#13"))
        #expect(await other.inputs().count == 1)
        #expect(elsewhere.eventTypes.isEmpty)
    }

    @Test("A resolution and an edit make their own calls and name what changed")
    func resolutionAndEdit() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        let handler = fixture.handler(level: .autonomous, cli: cli)

        let resolved = await handler.makeGitHubChange(fixture.resolution())
        #expect(resolved == .performed(BrokeredExternalActionReceipt(
            identifier: nil, url: "https://github.com/example/repo/pull/12"
        )))
        // Resolving again leaves the same state, so it is not held back.
        #expect(await handler.makeGitHubChange(fixture.resolution()) == resolved)

        let edited = await handler.makeGitHubChange(try fixture.edit(title: "Fix the build\n", description: "Why.\n"))
        #expect(edited == resolved)
        let calls = await cli.argumentLists()
        #expect(Array(calls[4].prefix(6)) == [
            "api", "repos/example/repo/pulls/12", "--hostname", "github.com", "--method", "PATCH"
        ])
        #expect(await cli.inputs().last == ["title": "Fix the build", "body": "Why."])
        // An empty description is one GitHub takes: it clears the pull request's.
        #expect(await handler.makeGitHubChange(try fixture.edit(title: "Fix the build", description: "\n")) == resolved)
        #expect(await cli.inputs().last == ["title": "Fix the build", "body": ""])
        #expect(fixture.shownRecords.map(\.title) == [
            "Resolved a review thread on pull request #12",
            "Resolved a review thread on pull request #12",
            "Changed the title and description of pull request #12",
            "Changed the title and description of pull request #12"
        ])
        #expect(fixture.shownRecords.map(\.kind) == [
            .githubThreadResolution, .githubThreadResolution, .githubPullRequestEdit, .githubPullRequestEdit
        ])
    }

    @Test("A comment already posted is not posted again")
    func commentIsPostedOnce() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        let handler = fixture.handler(level: .autonomous, cli: cli)
        let request = try fixture.comment("Looks good.")

        _ = await handler.makeGitHubChange(request)
        let again = await handler.makeGitHubChange(request)

        guard case .refused(let message) = again else {
            Issue.record("\(again)")
            return
        }
        #expect(message.contains("already made this exact change"))
        #expect(message.contains("https://github.com/example/repo/pull/12#issuecomment-7"))
        #expect(await cli.argumentLists().count == 1)
    }

    @Test("A refusal from GitHub changed nothing, and a lost answer is not sent twice")
    func refusalAndLostAnswer() async throws {
        let refusing = try Fixture()
        let cli = FakeCLI(failure: .refusal("gh: Not Found (HTTP 404)"))
        let handler = refusing.handler(level: .autonomous, cli: cli)
        let request = try refusing.comment("Looks good.")

        #expect(await handler.makeGitHubChange(request) == .refused(message: "gh: Not Found (HTTP 404)"))
        #expect(refusing.eventTypes == [GitHubChangeEventTypes.dispatched, GitHubChangeEventTypes.rejected])
        #expect(refusing.shownRecords.isEmpty)
        // Nothing changed, so the same request can be made once it can work.
        await cli.stopFailing()
        guard case .performed = await handler.makeGitHubChange(request) else {
            Issue.record("a refused change could not be asked for again")
            return
        }

        let losing = try Fixture()
        let dropped = FakeCLI(failure: .transport)
        let lossy = losing.handler(level: .autonomous, cli: dropped)
        let lost = try losing.comment("Looks good.")
        guard case .uncertain = await lossy.makeGitHubChange(lost) else {
            Issue.record("a lost answer was not reported as uncertain")
            return
        }
        #expect(losing.eventTypes == [GitHubChangeEventTypes.dispatched, GitHubChangeEventTypes.indeterminate])
        await dropped.stopFailing()
        guard case .uncertain = await lossy.makeGitHubChange(lost) else {
            Issue.record("a change that may have been made was sent again")
            return
        }
        #expect(await dropped.argumentLists().count == 1)
    }

    @Test("Only what gh reports as GitHub's refusal counts as one")
    func refusalClassification() {
        #expect(GitHubChangeService.isDefiniteRefusal("gh: Not Found (HTTP 404)", graphQL: false))
        #expect(GitHubChangeService.isDefiniteRefusal("gh: Validation Failed (HTTP 422)", graphQL: false))
        #expect(GitHubChangeService.isDefiniteRefusal("gh: Could not resolve to a node with the global id of 'x'", graphQL: true))
        #expect(GitHubChangeService.isDefiniteRefusal("GitHub CLI (gh) is not installed.", graphQL: false))
        #expect(!GitHubChangeService.isDefiniteRefusal("gh: Bad Gateway (HTTP 502)", graphQL: false))
        // Without a message of its own, gh prints the bare status. A gateway's
        // 5xx on a GraphQL call is not a GraphQL error: the reply may be posted.
        #expect(GitHubChangeService.isDefiniteRefusal("gh: HTTP 404", graphQL: false))
        #expect(GitHubChangeService.isDefiniteRefusal("gh: HTTP 403\ngh: This API operation needs the \"repo\" scope.", graphQL: true))
        #expect(!GitHubChangeService.isDefiniteRefusal("gh: HTTP 502", graphQL: true))
        #expect(!GitHubChangeService.isDefiniteRefusal("gh: HTTP 504\n", graphQL: true))
        #expect(!GitHubChangeService.isDefiniteRefusal("gh: HTTP 502", graphQL: false))
        #expect(!GitHubChangeService.isDefiniteRefusal("gh: Server Error (HTTP 500)", graphQL: true))
        #expect(!GitHubChangeService.isDefiniteRefusal("gh: Something went wrong while executing your query", graphQL: true))
        #expect(!GitHubChangeService.isDefiniteRefusal("gh: unexpected answer", graphQL: false))
        #expect(!GitHubChangeService.isDefiniteRefusal("git timed out after 300s", graphQL: true))
        #expect(!GitHubChangeService.isDefiniteRefusal("The network connection was lost.", graphQL: false))
        // A name that did not resolve: gh never reached GitHub.
        #expect(GitHubChangeService.isDefiniteRefusal(
            "error connecting to api.github.com\ncheck your internet connection or https://githubstatus.com", graphQL: true
        ))
    }

    @Test("A file rewritten after the request is not the change that was asked")
    func rewrittenFileIsRefused() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        let request = try fixture.comment("Looks good.")
        try fixture.write("Something else entirely.", to: "pr12_comment.md")

        let outcome = await fixture.handler(level: .autonomous, cli: cli).makeGitHubChange(request)

        guard case .refused(let message) = outcome else {
            Issue.record("\(outcome)")
            return
        }
        #expect(message.contains("changed after you asked"))
        #expect(await cli.argumentLists().isEmpty)
        #expect(fixture.eventTypes.isEmpty)
    }

    @Test("A resolution whose answer was lost can be asked again; a comment is told how to go on")
    func lostAnswerOfAChangeThatCanBeRepeated() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI(failure: .transport)
        let handler = fixture.handler(level: .autonomous, cli: cli)
        guard case .uncertain(let message) = await handler.makeGitHubChange(fixture.resolution()) else {
            Issue.record("a lost answer was not reported as uncertain")
            return
        }
        #expect(message.contains("Asking again is safe"))
        await cli.stopFailing()
        guard case .performed = await handler.makeGitHubChange(fixture.resolution()) else {
            Issue.record("a resolution could not be asked for again after a lost answer")
            return
        }

        let other = try Fixture()
        let dropped = FakeCLI(failure: .transport)
        guard case .uncertain(let held) = await other.handler(level: .autonomous, cli: dropped)
            .makeGitHubChange(try other.comment("Looks good.")) else {
            Issue.record("a lost answer was not reported as uncertain")
            return
        }
        #expect(held.contains("file with a new name"))
    }

    @Test("Nothing is sent once the check took too long or the run has ended")
    func nothingIsSentLate() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        let clock = Clock(times: [0, GitHubChangeService.longestCheckSeconds + 1])
        let slow = fixture.handler(level: .autonomous, cli: cli, now: clock.next)
        guard case .refused(let message) = await slow.makeGitHubChange(try fixture.reply("Done.")) else {
            Issue.record("a change was sent after its check outlasted the wait")
            return
        }
        #expect(message.contains("took too long"))
        // Only the thread was read.
        #expect(await cli.argumentLists().count == 1)
        #expect(fixture.eventTypes.isEmpty)

        // The wait counts from when the tool asked, not from when ASTRA got to it.
        let queued = Date().addingTimeInterval(-(GitHubChangeService.longestCheckSeconds + 1))
        guard case .refused(let late) = await fixture.handler(level: .autonomous, cli: cli)
            .makeGitHubChange(try fixture.comment("Looks good."), askedAt: queued) else {
            Issue.record("a change was sent after its caller had stopped waiting")
            return
        }
        #expect(late.contains("took too long"))

        // A run whose provider has returned still says running until it is
        // settled; one that was settled says so.
        let endings: [(TaskRun) -> Void] = [{ $0.completedAt = Date() }, { $0.completedAt = nil; $0.status = .completed }]
        for end in endings {
            end(fixture.run)
            guard case .refused(let ended) = await fixture.handler(level: .autonomous, cli: cli)
                .makeGitHubChange(try fixture.comment("Looks good.")) else {
                Issue.record("a change was sent for a run that had ended")
                return
            }
            #expect(ended.contains("has ended"))
        }
        // Nor does a level that asks record a request for a run past its end:
        // the asking happened there, and no card would name it.
        guard case .refused(let asked) = await fixture.handler(level: .review, cli: cli)
            .makeGitHubChange(try fixture.comment("Looks good.")) else {
            Issue.record("a run that had ended was told the user would be asked")
            return
        }
        #expect(asked.contains("has ended"))
        #expect(await cli.argumentLists().count == 1)
        #expect(fixture.eventTypes.isEmpty)
    }

    // MARK: - A level that asks

    @Test("Ask posts nothing, asks with one card when the run ends, and posts once the card is allowed")
    func askPostsAfterTheCardIsAllowed() async throws {
        for level in [AgentPolicyLevel.review, .custom, .network] {
            let fixture = try Fixture()
            let cli = FakeCLI()
            let request = try fixture.comment("Thanks, fixed in the last commit.")

            let first = await fixture.handler(level: level, cli: cli).makeGitHubChange(request)

            #expect(first == .awaitingReview, "\(level.rawValue)")
            #expect(await cli.argumentLists().isEmpty)
            #expect(fixture.eventTypes == [GitHubChangeEventTypes.requested])
            #expect(!TaskRuntimePermissionOpenRequestStore.hasOpenRequest(for: fixture.task))

            // The run ends: its request becomes the standard permission card.
            RunBoundaryDiscovery.recordWhatTheRunLeftForTheUser(
                task: fixture.task, run: fixture.run, modelContext: fixture.context, policyLevel: level
            )
            let payload = try #require(TaskRuntimePermissionOpenRequestStore.latestRequestPayload(for: fixture.task))
            let approval = try #require(PermissionApprovalEventPayload.decoded(from: payload))
            guard case .shell(let command, _) = approval.request else {
                Issue.record("the card does not ask about a command")
                return
            }
            #expect(command == GitHubChangeHostControlOperations.relayCommand(for: request))
            #expect(approval.continuation?.runID == fixture.run.id)
            let decision = try #require(TaskRuntimePermissionOpenRequestStore.state(for: fixture.task).decision)
            #expect(decision.title == "GitHub change needs permission")
            #expect(decision.summary == "The agent asked ASTRA to comment on example/repo#12 with the text in pr12_comment.md.")
            #expect(decision.scope == "Scope: one time for this run.")
            // The comment's text is in its file, not in the permission record.
            #expect(!payload.contains("Thanks, fixed"))
            // An approval of this card is for one run, never "similar" ones.
            #expect(TaskRuntimePermissionOpenRequestStore.state(for: fixture.task).taskScopedGrants.isEmpty)
            #expect(try TaskPermissionContinuation.applyBlockingOutcomeIfNeeded(
                task: fixture.task, run: fixture.run, modelContext: fixture.context, persist: {}
            ))

            // Allowing it queues a continuation that holds the card's grants,
            // as the app passes them on, and is told what to do with them.
            guard case .queued(let submission) = PermissionApprovalResolutionService.approve(
                task: fixture.task, scope: .once, modelContext: fixture.context, persist: { try fixture.context.save() }
            ) else {
                Issue.record("allowing the card did not continue the turn (\(level.rawValue))")
                return
            }
            #expect(!TaskRuntimePermissionOpenRequestStore.hasOpenRequest(for: fixture.task))
            let source = try #require(TaskHistoryRead.event(id: submission.eventID, in: fixture.task))
            let resume = try #require(ExecutionRequestSubmissionService.decodeSourcePayload(source))
            #expect(resume.message?.contains("repeating the same GitHub tool call") == true)
            #expect(resume.message?.contains("Start shell calls") == false)
            // The words the thread and the lifecycle know a generated resume
            // prompt by, so it is never shown as something the user wrote.
            #expect(resume.message?.lowercased().hasPrefix("astra approved one-time runtime permission") == true)
            let grants = try #require(resume.executionPolicyOverride?.permissionGrants)
            let continuation = fixture.newRun()
            let second = await fixture.handler(level: level, cli: cli, run: continuation, grants: grants)
                .makeGitHubChange(request)

            #expect(second == .performed(BrokeredExternalActionReceipt(
                identifier: nil, url: "https://github.com/example/repo/pull/12#issuecomment-7"
            )), "\(level.rawValue)")
            #expect(fixture.shownRecords.first?.authorization == .userReviewed)
        }
    }

    @Test("An approval allows the text the card named and nothing else")
    func approvalIsForTheExactChange() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        let request = try fixture.comment("Thanks, fixed in the last commit.")
        _ = await fixture.handler(level: .review, cli: cli).makeGitHubChange(request)
        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: fixture.run, modelContext: fixture.context) == 1)
        let grants = TaskRuntimePermissionOpenRequestStore.latestApprovalGrants(for: fixture.task)
        let continuation = fixture.newRun()

        // The pattern beside the content grant matches any change, so alone it allows none.
        let patternOnly = grants.filter { !ShellCommandRiskClassifier.isContentGrant($0) }
        #expect(!patternOnly.isEmpty && patternOnly.count < grants.count)
        #expect(await fixture.handler(level: .review, cli: cli, run: continuation, grants: patternOnly)
            .makeGitHubChange(request) == .awaitingReview)

        // Other text in the same file, for the same pull request, is a change the user has not seen.
        let rewritten = try fixture.comment("Actually, merge it as it is.")
        if case .performed = await fixture.handler(level: .review, cli: cli, run: continuation, grants: grants)
            .makeGitHubChange(rewritten) {
            Issue.record("text the card did not name was posted")
        }
        // So is the approved text on another pull request.
        try fixture.write("Thanks, fixed in the last commit.", to: "pr12_comment.md")
        let elsewhere = GitHubChangeRequest(
            change: .comment, repository: "example/repo", number: 13, threadID: nil, text: request.text, title: nil
        )
        if case .performed = await fixture.handler(level: .review, cli: cli, run: continuation, grants: grants)
            .makeGitHubChange(elsewhere) {
            Issue.record("the approved text was posted on a pull request the card did not name")
        }
        #expect(await cli.argumentLists().isEmpty)

        // The change the card named still goes through.
        guard case .performed = await fixture.handler(level: .review, cli: cli, run: continuation, grants: grants)
            .makeGitHubChange(request) else {
            Issue.record("the approved change was not made")
            return
        }
    }

    @Test("Several changes asked in one run are one card, and one approval allows each of them")
    func severalChangesAreOneCard() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        let handler = fixture.handler(level: .review, cli: cli)
        let first = try fixture.reply("Done.", file: "reply1.md")
        let second = try fixture.reply("Also done.", file: "reply2.md")
        let resolution = fixture.resolution()
        for request in [first, second, resolution, first] {
            #expect(await handler.makeGitHubChange(request) == .awaitingReview)
        }

        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: fixture.run, modelContext: fixture.context) == 3)

        let decision = try #require(TaskRuntimePermissionOpenRequestStore.state(for: fixture.task).decision)
        #expect(decision.title == "3 GitHub changes need permission")
        #expect(decision.summary == "The agent asked ASTRA to make 3 changes on GitHub: reply in 2 review threads on "
            + "pull request example/repo#12 with the text in reply1.md, reply2.md; resolve a review thread on pull "
            + "request example/repo#12.")
        #expect(TaskRuntimePermissionOpenRequestStore.openRequestPayloads(for: fixture.task).count == 1)

        let grants = TaskRuntimePermissionOpenRequestStore.latestApprovalGrants(for: fixture.task)
        let continuation = fixture.newRun()
        let approved = fixture.handler(level: .review, cli: cli, run: continuation, grants: grants)
        for request in [first, second, resolution] {
            guard case .performed = await approved.makeGitHubChange(request) else {
                Issue.record("\(request.change) was not made")
                return
            }
        }
        // A change the card did not name waits for its own.
        #expect(await approved.makeGitHubChange(try fixture.comment("One more thing.")) == .awaitingReview)
    }

    @Test("A later run's card replaces the one an earlier run left open, and carries what still waits")
    func laterCardReplacesEarlierOne() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        _ = await fixture.handler(level: .review, cli: cli).makeGitHubChange(try fixture.reply("First.", file: "reply1.md"))
        GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: fixture.run, modelContext: fixture.context)
        let later = fixture.newRun()
        _ = await fixture.handler(level: .review, cli: cli, run: later)
            .makeGitHubChange(try fixture.reply("Second.", file: "reply2.md"))

        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: later, modelContext: fixture.context) == 2)

        let open = TaskRuntimePermissionOpenRequestStore.openRequestPayloads(for: fixture.task)
        #expect(open.count == 1)
        #expect(PermissionApprovalEventPayload.decoded(from: open[0])?.continuation?.runID == later.id)

        // The run after that asks for nothing itself. The card still waits,
        // so it moves to that run, where it can still be allowed.
        let last = fixture.newRun()
        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: last, modelContext: fixture.context) == 2)
        let carried = TaskRuntimePermissionOpenRequestStore.openRequestPayloads(for: fixture.task)
        #expect(carried.count == 1)
        #expect(carried.first.flatMap(PermissionApprovalEventPayload.decoded(from:))?.continuation?.runID == last.id)

        // A file rewritten since no longer holds the change that was asked,
        // so that change is left off the next card.
        try fixture.write("Something else entirely.", to: "reply1.md")
        #expect(GitHubChangeApproval.offerPendingRequests(
            task: fixture.task, run: fixture.newRun(), modelContext: fixture.context
        ) == 1)
        let decision = try #require(TaskRuntimePermissionOpenRequestStore.state(for: fixture.task).decision)
        #expect(decision.summary.contains("reply2.md") && !decision.summary.contains("reply1.md"))

        // With nothing waiting, a run leaves no card.
        let quiet = try Fixture()
        #expect(GitHubChangeApproval.offerPendingRequests(task: quiet.task, run: quiet.run, modelContext: quiet.context) == 0)
        #expect(!TaskRuntimePermissionOpenRequestStore.hasOpenRequest(for: quiet.task))
    }

    @Test("Two changes cannot share one file while they wait")
    func eachWaitingChangeKeepsItsOwnFile() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        let handler = fixture.handler(level: .review, cli: cli)
        let first = try fixture.reply("For the first thread.")
        #expect(await handler.makeGitHubChange(first) == .awaitingReview)

        // The same file, rewritten for another thread: the first reply's text is gone.
        let second = try fixture.reply("For the second thread.", thread: "PRRT_kwDOExample34")
        guard case .refused(let message) = await handler.makeGitHubChange(second) else {
            Issue.record("two waiting changes were allowed to share reply.md")
            return
        }
        #expect(message.contains("Each change keeps its own file"))
        #expect(fixture.eventTypes == [GitHubChangeEventTypes.requested])

        // With the first text back and the second in its own file, both wait.
        #expect(await handler.makeGitHubChange(try fixture.reply("For the first thread.")) == .awaitingReview)
        #expect(await handler.makeGitHubChange(
            try fixture.reply("For the second thread.", file: "reply2.md", thread: "PRRT_kwDOExample34")
        ) == .awaitingReview)
        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: fixture.run, modelContext: fixture.context) == 2)
    }

    @Test("A change waiting on an earlier run's card keeps its file too")
    func carriedChangeKeepsItsFile() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        let first = try fixture.reply("For the first thread.")
        #expect(await fixture.handler(level: .review, cli: cli).makeGitHubChange(first) == .awaitingReview)
        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: fixture.run, modelContext: fixture.context) == 1)

        // Another card continued the turn, and the reply still waits on its own.
        let next = fixture.newRun()
        let handler = fixture.handler(level: .review, cli: cli, run: next)
        let second = try fixture.reply("For the second thread.", thread: "PRRT_kwDOExample34")
        guard case .refused(let message) = await handler.makeGitHubChange(second) else {
            Issue.record("a reply took the file of one that waits on an earlier card")
            return
        }
        #expect(message.contains("Each change keeps its own file"))

        // With the first text back and the second in its own file, the next card names both.
        try fixture.write("For the first thread.", to: "reply.md")
        #expect(await handler.makeGitHubChange(
            try fixture.reply("For the second thread.", file: "reply2.md", thread: "PRRT_kwDOExample34")
        ) == .awaitingReview)
        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: next, modelContext: fixture.context) == 2)
    }

    @Test("A level that asks does not promise a card for a comment already posted, and asks again for a resolution")
    func sentChangesAreAnsweredBeforeAsking() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        // Made earlier in the task, at a level that did not ask.
        let comment = try fixture.comment("Looks good.")
        _ = await fixture.handler(level: .autonomous, cli: cli).makeGitHubChange(comment)
        _ = await fixture.handler(level: .autonomous, cli: cli).makeGitHubChange(fixture.resolution())

        let later = fixture.newRun()
        let asking = fixture.handler(level: .review, cli: cli, run: later)
        guard case .refused(let message) = await asking.makeGitHubChange(comment) else {
            Issue.record("a comment already posted was promised to the user")
            return
        }
        #expect(message.contains("already made this exact change"))
        // A thread someone reopened can be resolved again, so that is asked about.
        #expect(await asking.makeGitHubChange(fixture.resolution()) == .awaitingReview)
        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: later, modelContext: fixture.context) == 1)
    }

    @Test("A repository spelled in another case is the same change")
    func repositoryCaseDoesNotChangeTheChange() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        let asked = try fixture.comment("Looks good.")
        let spelled = GitHubChangeRequest(
            change: .comment, repository: "Example/Repo", number: 12, threadID: nil, text: asked.text, title: nil
        )
        _ = await fixture.handler(level: .review, cli: cli).makeGitHubChange(spelled)
        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: fixture.run, modelContext: fixture.context) == 1)
        let grants = TaskRuntimePermissionOpenRequestStore.latestApprovalGrants(for: fixture.task)
        let continuation = fixture.newRun()

        guard case .performed = await fixture.handler(level: .review, cli: cli, run: continuation, grants: grants)
            .makeGitHubChange(asked) else {
            Issue.record("the allowed change was not made under the other spelling")
            return
        }
        // One comment, whichever way the repository is written.
        guard case .refused(let message) = await fixture.handler(level: .autonomous, cli: cli, run: continuation)
            .makeGitHubChange(spelled) else {
            Issue.record("the same comment was posted twice")
            return
        }
        #expect(message.contains("already made this exact change"))
        #expect(await cli.argumentLists().count == 1)
    }

    @Test("Auto leaves no card, and a request ASTRA cannot record is not promised")
    func noCardInAutoAndNoPromiseWithoutARecord() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        _ = await fixture.handler(level: .autonomous, cli: cli).makeGitHubChange(try fixture.comment("Looks good."))
        RunBoundaryDiscovery.recordWhatTheRunLeftForTheUser(
            task: fixture.task, run: fixture.run, modelContext: fixture.context, policyLevel: .autonomous
        )
        #expect(!TaskRuntimePermissionOpenRequestStore.hasOpenRequest(for: fixture.task))

        let failing = try Fixture()
        let outcome = await failing.handler(level: .review, cli: cli, save: { _, _, _ in throw CocoaError(.fileWriteUnknown) })
            .makeGitHubChange(try failing.comment("Looks good."))
        guard case .refused(let message) = outcome else {
            Issue.record("\(outcome)")
            return
        }
        #expect(message.contains("could not record this request"))
        #expect(failing.eventTypes.isEmpty)
    }

    @Test("A card left behind by another card's answer moves to the run that follows")
    func cardIsCarriedToTheNextRun() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        let reply = try fixture.reply("Done.", file: "reply1.md")
        _ = await fixture.handler(level: .review, cli: cli).makeGitHubChange(reply)
        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: fixture.run, modelContext: fixture.context) == 1)
        let firstCard = try #require(TaskRuntimePermissionOpenRequestStore.latestRequestPayload(for: fixture.task))

        // Another card on the same run was answered first and continued the
        // turn. A later run exists now, so the first card cannot be allowed.
        let next = fixture.newRun()
        let resolution = fixture.resolution()
        _ = await fixture.handler(level: .review, cli: cli, run: next).makeGitHubChange(resolution)
        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: next, modelContext: fixture.context) == 2)

        let open = TaskRuntimePermissionOpenRequestStore.openRequestPayloads(for: fixture.task)
        #expect(open.count == 1)
        #expect(open.first != firstCard)
        let approval = try #require(open.first.flatMap(PermissionApprovalEventPayload.decoded(from:)))
        #expect(approval.continuation?.runID == next.id)
        guard case .shell(let command, _) = approval.request else {
            Issue.record("the card does not ask about a command")
            return
        }
        #expect(command == [reply, resolution].map(GitHubChangeHostControlOperations.relayCommand(for:))
            .joined(separator: GitHubChangeHostControlOperations.commandSeparator))
        // Asking again at the same boundary leaves the card as it is.
        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: next, modelContext: fixture.context) == 2)
        #expect(TaskRuntimePermissionOpenRequestStore.openRequestPayloads(for: fixture.task) == open)

        let grants = TaskRuntimePermissionOpenRequestStore.latestApprovalGrants(for: fixture.task)
        let approved = fixture.handler(level: .review, cli: cli, run: fixture.newRun(), grants: grants)
        for request in [reply, resolution] {
            guard case .performed = await approved.makeGitHubChange(request) else {
                Issue.record("\(request.change) was not made")
                return
            }
        }
    }

    @Test("A card the user answered with a new message is closed, not carried")
    func cardIsNotCarriedPastANewMessage() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        _ = await fixture.handler(level: .review, cli: cli).makeGitHubChange(try fixture.reply("Done.", file: "reply1.md"))
        GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: fixture.run, modelContext: fixture.context)
        #expect(TaskRuntimePermissionOpenRequestStore.hasOpenRequest(for: fixture.task))
        fixture.context.insert(TaskEvent(task: fixture.task, type: "user.message", payload: "Never mind, look at the tests."))
        try fixture.context.save()

        let next = fixture.newRun()
        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: next, modelContext: fixture.context) == 0)
        #expect(!TaskRuntimePermissionOpenRequestStore.hasOpenRequest(for: fixture.task))
        // The change the user left behind no longer holds its file.
        #expect(await fixture.handler(level: .review, cli: cli, run: next)
            .makeGitHubChange(try fixture.reply("Something else.", file: "reply1.md")) == .awaitingReview)
    }

    @Test("A turn the user has already written past leaves no card")
    func noCardForATurnTheUserLeft() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        #expect(await fixture.handler(level: .review, cli: cli).makeGitHubChange(try fixture.reply("Done.")) == .awaitingReview)
        // Sent while the run was still going: allowing a card bound to this
        // run would continue nothing.
        fixture.context.insert(TaskEvent(task: fixture.task, type: "user.message", payload: "Never mind, look at the tests."))
        try fixture.context.save()

        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: fixture.run, modelContext: fixture.context) == 0)
        #expect(!TaskRuntimePermissionOpenRequestStore.hasOpenRequest(for: fixture.task))
    }

    @Test("One card asks about at most twenty changes, and the call past that says so")
    func cardHasRoomForTwenty() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        let handler = fixture.handler(level: .review, cli: cli)
        var first: GitHubChangeRequest?
        for index in 1...GitHubChangeApproval.maximumChangesPerRequest {
            let request = try fixture.reply("Done \(index).", file: "reply\(index).md")
            first = first ?? request
            #expect(await handler.makeGitHubChange(request) == .awaitingReview)
        }
        guard case .refused(let message) = await handler.makeGitHubChange(try fixture.reply("One more.", file: "extra.md")) else {
            Issue.record("a change past the card's room was promised to the user")
            return
        }
        #expect(message.contains("at most 20 GitHub changes"))
        // A waiting change keeps its place while its file holds other text:
        // the text can be put back before the run ends.
        try fixture.write("Something else.", to: "reply1.md")
        guard case .refused = await handler.makeGitHubChange(try fixture.reply("One more.", file: "extra.md")) else {
            Issue.record("a place on the card was given away while its change still waited")
            return
        }
        try fixture.write("Done 1.", to: "reply1.md")
        // One that is already waiting is still answered as waiting.
        #expect(await handler.makeGitHubChange(try #require(first)) == .awaitingReview)
        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: fixture.run, modelContext: fixture.context) == 20)

        // The card's changes still wait in the run that follows, so they count there too.
        let next = fixture.handler(level: .review, cli: cli, run: fixture.newRun())
        guard case .refused = await next.makeGitHubChange(try fixture.reply("One more.", file: "extra.md")) else {
            Issue.record("a carried card was given more than its room")
            return
        }
    }

    @Test("A change GitHub would not take is refused before the user is asked")
    func unusableTextIsRefusedBeforeAsking() async throws {
        let fixture = try Fixture()
        let cli = FakeCLI()
        let twoLines = try fixture.edit(title: "Fix the build\nand more", description: "Why.")
        guard case .refused(let message) = await fixture.handler(level: .review, cli: cli).makeGitHubChange(twoLines) else {
            Issue.record("a title of two lines was promised to the user")
            return
        }
        #expect(message.contains("on one line"))
        guard case .refused(let blank) = await fixture.handler(level: .review, cli: cli)
            .makeGitHubChange(try fixture.comment(" \n")) else {
            Issue.record("a comment without text was promised to the user")
            return
        }
        #expect(blank.contains("is empty"))
        #expect(fixture.eventTypes.isEmpty)
        #expect(GitHubChangeApproval.offerPendingRequests(task: fixture.task, run: fixture.run, modelContext: fixture.context) == 0)
    }

    @Test("Only a GitHub change request gets the GitHub change card")
    func cardTextIsForChangeRequestsOnly() {
        #expect(GitHubChangeApprovalText(command: "gh pr comment 12 --body hello") == nil)
        #expect(GitHubChangeApprovalText(command: "astra-host-control github -- pr view 12") == nil)
        #expect(GitHubChangeApprovalText(
            command: "astra-host-control github --operation post-comment --repository o/r --number 12 --text-file c.md"
        ) == nil)
        let edit = GitHubChangeApprovalText(
            command: "astra-host-control github --operation edit-pull-request --repository o/r --number 12 "
                + "--title-file t.txt --title-sha256 \(String(repeating: "c", count: 64))"
        )
        #expect(edit?.body == "The agent asked ASTRA to change the title of pull request o/r#12 to the text in t.txt.")
        #expect(GitHubChangeApproval.resumeMessage(approvedPayload: "not a payload") == nil)
    }

    // MARK: - Fixture

    /// Answers with each time in turn, then keeps answering the last.
    private final class Clock: @unchecked Sendable {
        private var times: [TimeInterval]
        init(times: [TimeInterval]) { self.times = times }
        func next() -> Date {
            Date(timeIntervalSinceReferenceDate: times.count > 1 ? times.removeFirst() : times[0])
        }
    }

    private actor FakeCLI: GitHubReviewCLI {
        enum Failure { case refusal(String), transport }

        private var failure: Failure?
        private let threadNumber: Int
        private var argumentsSeen: [[String]] = []
        private var inputsSeen: [[String: String]] = []

        init(failure: Failure? = nil, threadNumber: Int = 12) {
            self.failure = failure
            self.threadNumber = threadNumber
        }

        func stopFailing() { failure = nil }
        func argumentLists() -> [[String]] { argumentsSeen }
        /// Each call's JSON input, flattened: `variables.thread` and so on.
        func inputs() -> [[String: String]] { inputsSeen }

        func run(at repositoryPath: String, arguments: [String], label: String) async throws -> String {
            argumentsSeen.append(arguments)
            let inputIndex = try #require(arguments.firstIndex(of: "--input"))
            let object = try #require(try JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: arguments[inputIndex + 1]))
            ) as? [String: Any])
            var flat: [String: String] = [:]
            for (key, value) in object {
                if let text = value as? String { flat[key] = text }
                for (inner, innerValue) in value as? [String: String] ?? [:] { flat["\(key).\(inner)"] = innerValue }
            }
            inputsSeen.append(flat)
            let query = flat["query"] ?? ""
            if query.hasPrefix("query") {
                return #"{"data":{"node":{"pullRequest":{"number":\#(threadNumber),"repository":{"nameWithOwner":"Example/Repo"}}}}}"#
            }
            switch failure {
            case .refusal(let message): throw GitHubCLIError.commandFailed(message)
            case .transport: throw URLError(.networkConnectionLost)
            case nil: break
            }
            if query.contains("addPullRequestReviewThreadReply") {
                return #"{"data":{"addPullRequestReviewThreadReply":{"comment":{"url":"https://github.com/example/repo/pull/12#discussion_r99"}}}}"#
            }
            if query.contains("resolveReviewThread") {
                return #"{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}"#
            }
            if arguments.contains("PATCH") {
                return #"{"number":12,"html_url":"https://github.com/example/repo/pull/12","title":"Fix the build"}"#
            }
            return #"{"id":7,"html_url":"https://github.com/example/repo/pull/12#issuecomment-7"}"#
        }
    }

    @MainActor
    final class Fixture {
        let root: URL
        let container: ModelContainer
        let context: ModelContext
        let task: AgentTask
        let run: TaskRun
        let folder: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("astra-github-change-\(UUID().uuidString)", isDirectory: true)
            let workspacePath = root.appendingPathComponent("workspace", isDirectory: true)
            try FileManager.default.createDirectory(at: workspacePath, withIntermediateDirectories: true)
            container = try ModelContainer(
                for: ASTRASchema.current,
                migrationPlan: ASTRAMigrationPlan.self,
                configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
            )
            context = container.mainContext
            let workspace = Workspace(name: "Changes", primaryPath: workspacePath.path)
            task = AgentTask(title: "Changes", goal: "Reply to the review on example/repo#12", workspace: workspace)
            run = TaskRun(task: task)
            context.insert(workspace)
            context.insert(task)
            context.insert(run)
            try context.save()
            folder = URL(fileURLWithPath: try TaskWorkspaceAccess(task: task).ensureTaskFolder())
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func newRun() -> TaskRun {
            let run = TaskRun(task: task)
            run.startedAt = Date().addingTimeInterval(1)
            context.insert(run)
            try? context.save()
            return run
        }

        func handler(
            level: AgentPolicyLevel,
            cli: some GitHubReviewCLI,
            run: TaskRun? = nil,
            grants: [PermissionGrant] = [],
            save: @escaping (AgentTask, ModelContext, String) throws -> Void = { _, context, _ in try context.save() },
            now: @escaping () -> Date = Date.init
        ) -> BrokeredExternalActionHandler {
            BrokeredExternalActionHandler(
                modelContext: context,
                taskID: task.id,
                runID: (run ?? self.run).id,
                policyLevel: level,
                approvalGrants: grants,
                makeChangeService: { GitHubChangeService(modelContext: $0, cli: cli, save: save, now: now) }
            )
        }

        func write(_ text: String, to name: String) throws {
            try Data(text.utf8).write(to: folder.appendingPathComponent(name))
        }

        /// What the broker sends: the bare name and the digest of the bytes on disk now.
        private func named(_ text: String, _ name: String) throws -> GitHubChangeRequest.NamedText {
            try write(text, to: name)
            return .init(
                fileName: name,
                contentDigest: SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            )
        }

        func comment(_ text: String) throws -> GitHubChangeRequest {
            GitHubChangeRequest(
                change: .comment, repository: "example/repo", number: 12, threadID: nil,
                text: try named(text, "pr12_comment.md"), title: nil
            )
        }

        func reply(
            _ text: String, file: String = "reply.md", thread: String = GitHubChangeServiceTests.thread
        ) throws -> GitHubChangeRequest {
            GitHubChangeRequest(
                change: .threadReply, repository: "example/repo", number: 12, threadID: thread,
                text: try named(text, file), title: nil
            )
        }

        func resolution() -> GitHubChangeRequest {
            GitHubChangeRequest(
                change: .threadResolution, repository: "example/repo", number: 12,
                threadID: GitHubChangeServiceTests.thread, text: nil, title: nil
            )
        }

        func edit(title: String, description: String) throws -> GitHubChangeRequest {
            GitHubChangeRequest(
                change: .pullRequestEdit, repository: "example/repo", number: 12, threadID: nil,
                text: try named(description, "description.md"), title: try named(title, "title.txt")
            )
        }

        /// Read as the app reads them, so an event taken back after a failed
        /// save is gone here as it is there.
        private var changeEvents: [TaskEvent] {
            TaskHistoryRead.events(for: task, ofTypes: [], orTypePrefix: "github.change.")
                .sorted { $0.timestamp < $1.timestamp }
        }

        var eventTypes: [String] { changeEvents.map(\.type) }

        /// The change receipts as the chat shows them.
        var shownRecords: [ExternalActionRecord] {
            changeEvents.compactMap {
                ExternalActionRecordProjection.record(
                    type: $0.type, payload: $0.payload, eventID: $0.id, timestamp: $0.timestamp
                )
            }
        }
    }
}
