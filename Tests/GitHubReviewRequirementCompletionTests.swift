import Foundation
import HostControlToolSupport
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// What ends a task whose user asked for comments on a pull request: the post
/// ASTRA made, whichever way it was made, or the user's own approval. Prod task
/// 702217ED had four comments on its pull request, and every turn and every
/// click on Approve result still ended in "Review and post the GitHub
/// comments".
@Suite("Finishing a task that was asked to comment on a pull request", .serialized)
@MainActor
struct GitHubReviewRequirementCompletionTests {
    // MARK: - A posted comment is the outcome

    @Test("A comment ASTRA posted on the pull request answers the request, for this turn and the next")
    func postedCommentCompletesTheTask() async throws {
        let fixture = try Fixture()
        let run = fixture.ask("post as comments  and tag the author")
        #expect(GitHubReviewPublicationRequirement.isPending(task: fixture.task))

        fixture.record(.comment, run: run)
        #expect(!GitHubReviewPublicationRequirement.isPending(task: fixture.task))
        #expect(await fixture.finish(run))
        #expect(fixture.task.status == .completed)

        let next = fixture.ask("ok. one mor time")
        #expect(await fixture.finish(next))
        #expect(fixture.errors.isEmpty)
    }

    @Test("A reply in a review thread is a comment on the pull request too")
    func postedReplyAnswersTheRequest() throws {
        let fixture = try Fixture()
        let run = fixture.ask("add your comment to the open thread and leave a comment")
        fixture.record(.threadReply, run: run)
        #expect(!GitHubReviewPublicationRequirement.isPending(task: fixture.task))
    }

    @Test("A change that posts no text does not answer the request", arguments: [
        GitHubChangeRequest.Change.threadResolution, .pullRequestEdit
    ])
    func otherChangesLeaveTheRequestOpen(change: GitHubChangeRequest.Change) throws {
        let fixture = try Fixture()
        let run = fixture.ask("post the comments")
        fixture.record(change, run: run)
        #expect(GitHubReviewPublicationRequirement.isPending(task: fixture.task))
    }

    @Test("A comment elsewhere, before the request, or never confirmed leaves the request open")
    func unrelatedCommentsLeaveTheRequestOpen() throws {
        let fixture = try Fixture()
        let first = fixture.ask("post the comment")
        fixture.record(.comment, run: first)
        let second = fixture.ask("post the comment")
        #expect(GitHubReviewPublicationRequirement.isPending(task: fixture.task))

        fixture.record(.comment, number: 13, run: second)
        fixture.record(.comment, repository: "example/other", run: second)
        fixture.record(.comment, type: GitHubChangeEventTypes.dispatched, run: second)
        fixture.record(.comment, type: GitHubChangeEventTypes.indeterminate, run: second)
        #expect(GitHubReviewPublicationRequirement.isPending(task: fixture.task))

        fixture.record(.comment, run: second)
        #expect(!GitHubReviewPublicationRequirement.isPending(task: fixture.task))
    }

    /// Auto posts a review only for a request nothing was posted for. A
    /// comment is not that review, so it must not stop the agent posting one.
    @Test("A comment does not stop Auto posting the review that was asked for")
    func commentLeavesAutoReviewPostingOpen() throws {
        let fixture = try Fixture()
        let run = fixture.ask("post the review")
        fixture.record(.comment, run: run)
        #expect(GitHubReviewPublicationRequirement.isOpenForUnreviewedPost(task: fixture.task))
    }

    // MARK: - The user's approval is final

    @Test("Approving a result whose comments were never posted completes the task and records why")
    func approvalFinishesWithoutAPost() async throws {
        let fixture = try Fixture()
        let run = fixture.ask("post the comments")
        #expect(await fixture.finish(run) == false)
        #expect(fixture.task.status == .pendingUser)
        #expect(fixture.errors.count == 1)

        await fixture.approve()

        #expect(fixture.task.status == .completed)
        #expect(fixture.errors.count == 1)
        #expect(run.status == .completed)
        #expect(run.typedStopReason == .completed)
        #expect(fixture.approvals == ["Task approved by user without posting to GitHub."])

        // The old request is settled: a later turn is not stopped for it, and
        // a new request to post is a new one.
        let next = fixture.ask("ok review again")
        #expect(await fixture.finish(next))
        let again = fixture.ask("post the comments")
        #expect(await fixture.finish(again) == false)
        #expect(GitHubReviewPublicationRequirement.isPending(task: fixture.task))
    }

    @Test("Approving an ordinary result records no skipped post")
    func ordinaryApprovalIsUnchanged() async throws {
        let fixture = try Fixture()
        let run = fixture.ask("post the comments")
        fixture.record(.comment, run: run)
        fixture.task.status = .pendingUser
        await fixture.approve()
        #expect(fixture.task.status == .completed)
        #expect(fixture.approvals == ["Task approved by user."])
    }

    // MARK: - Fixture

    @MainActor
    private final class Fixture {
        let container: ModelContainer
        let context: ModelContext
        let task: AgentTask
        private var clock = Date(timeIntervalSince1970: 1_000)

        init() throws {
            container = try ModelContainer(
                for: ASTRASchema.current,
                migrationPlan: ASTRAMigrationPlan.self,
                configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
            )
            context = container.mainContext
            task = AgentTask(title: "Review", goal: "Review https://github.com/example/repo/pull/12")
            context.insert(task)
            try context.save()
        }

        private func tick() -> Date {
            clock = clock.addingTimeInterval(1)
            return clock
        }

        /// A message and the run it starts.
        func ask(_ text: String) -> TaskRun {
            let run = TaskRun(task: task)
            run.startedAt = tick()
            context.insert(run)
            let message = TaskEvent(
                task: task, eventType: TaskEventTypes.Conversation.userMessage, payload: text, run: run
            )
            message.timestamp = tick()
            context.insert(message)
            task.status = .running
            try? context.save()
            return run
        }

        func record(
            _ change: GitHubChangeRequest.Change,
            repository: String = "example/repo",
            number: Int = 12,
            type: String = GitHubChangeEventTypes.receipt,
            run: TaskRun
        ) {
            let request = GitHubChangeRequest(
                change: change, repository: repository, number: number,
                threadID: change == .threadReply || change == .threadResolution ? "PRRT_example" : nil,
                text: change == .threadResolution ? nil : .init(fileName: "c.md", contentDigest: String(repeating: "a", count: 64))
            )
            let event = TaskEvent.structuredPayloadEvent(
                task: task, type: type,
                payload: GitHubChangeRecord(request: request, authorization: .autoPolicy), run: run
            )
            event.timestamp = tick()
            context.insert(event)
            try? context.save()
        }

        func finish(_ run: TaskRun) async -> Bool {
            let completed = await TaskSuccessfulCompletionService.apply(
                task: task, run: run, modelContext: context, successPayload: "Done.",
                permissionPolicy: .autonomous, reviewOriginURL: { _ in nil }
            )
            try? context.save()
            return completed
        }

        func approve() async {
            await TaskLifecycleCoordinator(modelContext: context, taskQueue: TaskQueue()).approveTask(task)?.value
        }

        var errors: [String] { payloads(TaskEventTypes.System.error.rawValue) }
        var approvals: [String] { payloads(TaskEventTypes.Task.approved.rawValue) }

        private func payloads(_ type: String) -> [String] {
            TaskHistoryRead.records(for: task, ofTypes: [type]).map(\.payload)
        }
    }
}
