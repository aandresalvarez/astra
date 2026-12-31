import Foundation
import SwiftUI
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// The new-task composer's worktree creation: which draft's checkout a new
/// task takes, the one creation that may run at a time, cancelling it, and
/// the cached worktree binding `body` reads. `ChatPanelView` owns the state;
/// the durable steps live in `NewTaskWorktreeComposerFlow` and
/// `TaskWorktreeService`.
extension ChatPanelView {
    var isPreparingWorktree: Bool { taskCreation.isPreparing }

    var composerDraft: AgentTask? {
        NewTaskWorktreeComposerFlow.liveDraft(draftTask, in: workspace)
            ?? NewTaskWorktreeComposerFlow.liveDraft(draftToLoad, in: workspace)
    }

    var worktreeBinding: TaskWorktreePayload? { cachedWorktreeBinding }

    /// Everything the binding depends on, read from the model only.
    /// The configured folders matter because the binding is valid only while
    /// its source repository is one of them. Changes on disk, such as a
    /// replaced worktree, aren't observable here, so submission refreshes too.
    struct WorktreeBindingSignature: Equatable {
        var draftID: UUID?
        var pin: String?
        var preparedEventID: UUID?
        var configuredPaths: [String]
    }

    var worktreeBindingSignature: WorktreeBindingSignature {
        let draft = composerDraft
        return WorktreeBindingSignature(
            draftID: draft?.id,
            pin: draft?.executionRootPath,
            preparedEventID: draft.flatMap(TaskWorktreeBinding.eventForInheritance(from:))?.id,
            configuredPaths: draft?.workspace.map { [$0.primaryPath] + $0.additionalPaths } ?? []
        )
    }

    func refreshWorktreeBinding() {
        cachedWorktreeBinding = composerDraft.flatMap(TaskWorktreeService.activeWorktreeBinding)
    }

    /// A draft that already has its worktree keeps it; anything else may opt in.
    var allowsWorktreeChoice: Bool { worktreeBinding == nil }

    /// The composer is fresh again: the per-task choice resets and then
    /// takes the workspace's starting value, as a new composer does.
    func resetWorktreeTaskChoice() {
        worktreeSelection.resetTaskChoice()
        NewTaskWorktreeComposerFlow.applyWorkspaceDefault(to: &worktreeSelection, draft: nil, workspace: workspace)
    }

    /// The worktree the next planning step or run creates, if any.
    var requestedWorktree: TaskWorktreeRequest? {
        allowsWorktreeChoice ? NewTaskWorktreeComposerFlow.launchRequest(worktreeSelection, recordedOn: composerDraft) : nil
    }

    /// A fresh composer whose workspace starts tasks in a worktree, while the
    /// repository lookup that decides the checkbox is still running.
    var awaitsWorkspaceWorktreeDefault: Bool {
        allowsWorktreeChoice
            && NewTaskWorktreeComposerFlow.awaitsWorkspaceDefault(worktreeSelection, draft: composerDraft, workspace: workspace)
    }

    var canSubmitWorktreeSelection: Bool {
        !allowsWorktreeChoice || (worktreeSelection.canSubmit && !awaitsWorkspaceWorktreeDefault)
    }

    func reportTaskCreationError(_ error: Error) {
        guard !Task.isCancelled, !(error is CancellationError) else { return }
        taskCreationError = error.localizedDescription
        AppLogger.error("Task creation failed: \(error.localizedDescription)", category: "UI")
    }

    /// Stops waiting for the creation or planning preparation in flight and
    /// frees the composer. A Git operation that already finished leaves the
    /// draft bound to its worktree, which the composer then shows.
    func cancelTaskCreation() {
        chatReplyTask?.cancel()
        planGenerationTask?.cancel()
        taskCreation.detach()
        isThinking = false
        taskCreationError = nil
    }

    func performTaskCreation(_ action: @escaping @MainActor () async throws -> Void) {
        guard !isPreparingWorktree, !isThinking, !refusesArchivedWorkspace() else { return }
        refreshWorktreeBinding()
        guard canSubmitWorktreeSelection else {
            // Still looking the repository up: nothing is wrong, and it is over in a moment.
            if awaitsWorkspaceWorktreeDefault { return }
            return taskCreationError = worktreeSelection.submitError.localizedDescription
        }
        taskCreationError = nil
        taskCreation.start(action, onError: reportTaskCreationError)
    }

    /// With workspace navigation an archived workspace has no composer. In
    /// today's sidebar it has one, which says why it starts nothing.
    func refusesArchivedWorkspace() -> Bool {
        guard workspace?.isArchived == true else { return false }
        taskCreationError = WorkspaceArchivedError().errorDescription
        return true
    }

    func prepareTaskCheckout(_ task: AgentTask) async throws {
        guard canSubmitWorktreeSelection else {
            throw worktreeSelection.submitError
        }
        let draft = composerDraft
        let request = requestedWorktree
        do {
            if draft == nil, request != nil { try NewTaskWorktreeComposerFlow.keepConversation(messages, on: task) }
            try await TaskWorktreeService.prepare(
                task: task,
                request: request,
                inheritingFrom: NewTaskWorktreeComposerFlow.checkoutSource(draft: draft, isSelectedDraft: draftToLoad != nil),
                modeSource: draft,
                modelContext: modelContext, resourceQueue: taskQueue
            )
            try Task.checkCancellation()
        } catch {
            // A completed Git operation may already have saved the task with its
            // worktree. The draft keeps that worktree for retry, never a second one.
            if task.modelContext != nil {
                let recovered = try TaskWorktreeService.recoverFailedSubmission(
                    task: task, existingDraft: draft, modelContext: modelContext
                )
                // A cancelled creation's draft returns to this composer; one
                // detached by a workspace switch stays with the workspace it
                // began in.
                if recovered == nil || recovered?.workspace?.id == workspace?.id { draftTask = recovered }
            }
            throw error
        }
    }

    /// Planning reads the code the task will run in, so a requested worktree
    /// is created for the draft before the planner first runs.
    func ensurePlanningWorktree(for draft: AgentTask, branchTitle: String? = nil) async throws {
        guard let request = requestedWorktree else { return }
        try await taskCreation.preparing {
            try await TaskWorktreeService.prepare(
                task: draft, request: request, branchTitle: branchTitle, modelContext: modelContext, resourceQueue: taskQueue
            )
        }
        try Task.checkCancellation()
    }

    /// Template tasks take the checkout a quick run would; the conversation's
    /// draft holds a requested worktree for them.
    func templateCheckoutSource(branchTitle: String) async throws -> AgentTask? {
        guard requestedWorktree != nil else {
            return NewTaskWorktreeComposerFlow.checkoutSource(draft: composerDraft, isSelectedDraft: draftToLoad != nil)
        }
        guard let draft = try await saveDraft() else { throw TaskWorktreeCreationError.noDraft }
        try await ensurePlanningWorktree(for: draft, branchTitle: branchTitle)
        return draft
    }
}
