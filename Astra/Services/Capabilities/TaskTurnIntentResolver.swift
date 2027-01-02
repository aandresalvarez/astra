import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Who authored the text a submitted turn carries.
///
/// A user turn states intent. A generated continuation states none: it is
/// ASTRA telling the provider to carry on with the turn that was already
/// accepted, so its prose is an implementation detail of the resume protocol.
///
/// The distinction matters because activation text prunes the run's capability
/// scope. Approving a Jira credential prompt submits "ASTRA approved
/// task-scoped runtime permission…", which shares no token with "Jira" —
/// so the resumed run pruned out the very connector the user had just
/// approved, while unrelated capabilities matched on generic words like
/// "run" and "task". The user said yes and lost the thing they said yes to.
/// An approval adds authority; it must never subtract it.
enum TaskTurnAuthorship {
    case user
    case generatedContinuation
}

enum TaskTurnIntentResolver {
    private static let maxTurnCharacters = 8_000
    private static let maxObjectiveCharacters = 1_000
    /// Punctuation only, so eliding can never introduce a token that activates a capability.
    private static let elisionMarker = " \u{2026} "

    @MainActor
    static func capture(
        for task: AgentTask,
        sourceEventID: UUID?,
        acceptedTurn: String?,
        includeTaskInputs: Bool,
        authorship: TaskTurnAuthorship = .user
    ) -> TaskTurnIntentSnapshot {
        let submittedTurn: String?
        var textEventIDs = [sourceEventID].compactMap { $0 }
        switch authorship {
        case .user:
            submittedTurn = acceptedTurn
        case .generatedContinuation:
            // The turn being executed is still the last one the user accepted.
            let prior = latestPriorUserTurn(for: task, excluding: sourceEventID)
            submittedTurn = prior?.payload
            textEventIDs = [prior?.id].compactMap { $0 }
        }
        let currentTurn = bounded(
            firstNonEmpty(submittedTurn, task.goal),
            limit: maxTurnCharacters
        )
        let referential = isReferentialTurn(currentTurn)
        // A generated continuation already resolved to the prior user turn, so
        // inheriting it a second time would only duplicate the same prose.
        let inherited = referential ? latestPriorUserTurn(for: task, excluding: sourceEventID) : nil
        let inheritedTurn = inherited
            .map { bounded($0.payload, limit: maxTurnCharacters) }
            .flatMap { $0 == currentTurn ? nil : $0 }
        if inheritedTurn != nil, let inherited { textEventIDs.append(inherited.id) }
        let activeObjective = bounded(
            TaskContextStateManager.activeObjectiveText(for: task),
            limit: maxObjectiveCharacters
        )

        return TaskTurnIntentSnapshot(
            taskID: task.id,
            sourceEventID: sourceEventID,
            acceptedTurn: currentTurn,
            inheritedTurn: inheritedTurn,
            activeObjective: activeObjective.isEmpty ? nil : activeObjective,
            attachmentPaths: includeTaskInputs ? unique(task.inputs) : [],
            pinnedSkillIDs: unique(task.skills.map(\.id)),
            isReferential: referential,
            textEventIDs: textEventIDs
        )
    }

    static func preview(
        for task: AgentTask,
        acceptedTurn: String
    ) -> TaskTurnIntentSnapshot {
        let currentTurn = bounded(acceptedTurn, limit: maxTurnCharacters)
        let referential = isReferentialTurn(currentTurn)
        let inherited = referential ? latestPriorUserTurn(for: task, excluding: nil) : nil
        let inheritedTurn = inherited.map { bounded($0.payload, limit: maxTurnCharacters) }
        // Resolving the objective reconstructs the plan from the task's events,
        // and this runs after every pause in typing. `activationText` — the only
        // reader of `activeObjective` — consults it just for a referential turn
        // with nothing to inherit, so resolving it for an ordinary turn costs an
        // event walk whose answer is then discarded.
        let needsActiveObjective = referential && inheritedTurn == nil
        let activeObjective = needsActiveObjective
            ? bounded(
                TaskContextStateManager.activeObjectiveText(for: task),
                limit: maxObjectiveCharacters
            )
            : ""
        return TaskTurnIntentSnapshot(
            taskID: task.id,
            sourceEventID: nil,
            acceptedTurn: currentTurn,
            inheritedTurn: inheritedTurn,
            activeObjective: activeObjective.isEmpty ? nil : activeObjective,
            attachmentPaths: [],
            pinnedSkillIDs: unique(task.skills.map(\.id)),
            isReferential: referential,
            textEventIDs: [inherited?.id].compactMap { $0 }
        )
    }

    private static func latestPriorUserTurn(
        for task: AgentTask,
        excluding sourceEventID: UUID?
    ) -> TaskEvent? {
        let hiddenEventIDs = TaskPendingTurnMessageVisibility.pendingMessageEventIDs(for: task)
        return task.events
            .filter {
                $0.id != sourceEventID
                    && !hiddenEventIDs.contains($0.id)
                    && ($0.type == TaskEventTypes.Conversation.userMessage.rawValue
                        || $0.type == TaskPlanConversationEventTypes.userMessage)
            }
            .sorted { $0.timestamp > $1.timestamp }
            .first { event in
                let text = bounded(event.payload, limit: maxTurnCharacters)
                return !text.isEmpty
                    && !TaskContextStateManager.isGeneratedResumeInstruction(text)
                    && !isLowSignalAcknowledgement(text)
            }
    }

    private static func isReferentialTurn(_ text: String) -> Bool {
        let normalized = text
            .lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, normalized.count <= 180 else { return false }

        let exactPhrases: Set<String> = [
            "try again",
            "retry",
            "continue",
            "keep going",
            "go ahead",
            "please go ahead",
            "proceed",
            "please proceed",
            "do it",
            "do that",
            "please do it",
            "please do that"
        ]
        if exactPhrases.contains(normalized) {
            return true
        }

        let tokens = normalized
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let lowSignalTokens: Set<String> = [
            "again", "continue", "retry", "proceed", "please", "now",
            "it", "that", "this", "same", "ahead", "go", "do", "finish",
            "keep", "going", "working", "on", "with", "from", "where",
            "you", "left", "off", "the", "thing", "merge", "and"
        ]
        return !tokens.isEmpty && tokens.count <= 8 && tokens.allSatisfy(lowSignalTokens.contains)
    }

    private static func isLowSignalAcknowledgement(_ text: String) -> Bool {
        let tokens = text
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return true }
        let filler: Set<String> = [
            "ok", "okay", "k", "thanks", "thank", "you", "ty", "sure",
            "great", "perfect", "nice", "cool", "done", "lgtm", "sounds", "good"
        ]
        return tokens.allSatisfy(filler.contains)
    }

    private static func firstNonEmpty(_ values: String?...) -> String {
        for value in values {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }

    private static func bounded(_ value: String, limit: Int) -> String {
        let collapsed = value
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > limit else { return collapsed }
        // Keep both ends: activation text is matched against the whole turn, and a long
        // request usually names the tool it needs in its closing sentence ("...then file
        // it in Jira"). A head-only truncation silently drops that capability signal.
        let markerCount = elisionMarker.count
        guard limit > markerCount else { return String(collapsed.prefix(limit)) }
        let budget = limit - markerCount
        let headCount = budget - budget / 2
        let tailCount = budget - headCount
        return String(collapsed.prefix(headCount)) + elisionMarker + String(collapsed.suffix(tailCount))
    }

    private static func unique<T: Hashable>(_ values: [T]) -> [T] {
        var seen: Set<T> = []
        return values.filter { seen.insert($0).inserted }
    }
}
