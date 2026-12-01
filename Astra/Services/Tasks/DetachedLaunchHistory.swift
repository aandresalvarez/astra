import Foundation
import SwiftData
import ASTRAModels

/// Which of a task's events a launch copy carries.
///
/// A launch decides and writes its prompts from the copy, so the copy keeps
/// every event a launch rule can read, whatever its age: the first request,
/// an old approval, a worktree binding, a permission grant. It leaves out
/// the three records a run streams for the transcript: a tool call, its
/// output, and the model's reasoning. Those are read from the saved task, by
/// the thread, the post-run summaries and the publication evidence, never
/// from a launch copy. On a long task they are most of the history, and
/// copying them is most of what a send costs the main thread.
///
/// Leaving events out by type keeps what a launch reads the same. Leaving
/// them out by age would not. `TaskLaunchCopyEquivalenceTests` compares a
/// copy of each kind.
enum DetachedLaunchHistory: Equatable {
    /// Every event except the stream records.
    case launchRules
    /// Every event: the reference the equivalence tests compare against.
    case everything

    static let toolUse = TaskEventTypes.Tool.use.rawValue
    static let toolResult = TaskEventTypes.Tool.result.rawValue
    static let thinking = TaskEventTypes.Conversation.agentThinking.rawValue

    static func isStreamRecord(_ type: String) -> Bool {
        type == toolUse || type == toolResult || type == thinking
    }

    /// Saved and pending events alike, as `TaskHistoryRead` returns them. A
    /// copy of a copy has no model context and filters its own list.
    @MainActor
    func events(of source: AgentTask) -> [TaskEvent] {
        guard self == .launchRules else { return TaskHistoryRead.events(for: source) }
        guard let context = source.modelContext else {
            return source.events.filter { !$0.isDeleted && !Self.isStreamRecord($0.type) }
        }
        let owner = source.persistentModelID
        let taskID = source.id
        let toolUse = Self.toolUse
        let toolResult = Self.toolResult
        let thinking = Self.thinking
        // The portable form selects by task ID, as `TaskHistoryRead` does,
        // and the owner check below drops an imported copy's rows. The
        // indexed form is the one the event compactor uses.
        let portable = #Predicate<TaskEvent> {
            $0.task?.id == taskID && $0.type != toolUse && $0.type != toolResult && $0.type != thinking
        }
        let predicate = TaskOwnerPredicate.pick(
            for: owner, in: context,
            indexed: TaskOwnerPredicate.events(ownedBy: owner, excludingTypes: toolUse, toolResult, thinking),
            portable: portable)
        var descriptor = FetchDescriptor(predicate: predicate)
        descriptor.relationshipKeyPathsForPrefetching = [\TaskEvent.run]
        guard let rows = try? context.fetch(descriptor) else {
            return source.events.filter { !$0.isDeleted && !Self.isStreamRecord($0.type) }
        }
        return rows.filter {
            !$0.isDeleted && $0.task?.persistentModelID == owner && !Self.isStreamRecord($0.type)
        }
    }
}
