import Foundation
import ASTRACore
import ASTRAModels

enum PromptContextSectionProviderID: String, Sendable, CaseIterable {
    case agentTeam = "agent-team"
    case currentTask = "current-task"
    case followUpIntro = "follow-up-intro"
    case threadState = "thread-state"
    case contextSourceIndex = "context-source-index"
    case nativeContinuation = "native-continuation"
    case conversationHistory = "conversation-history"
    case changedFiles = "changed-files"
    case workspaceInstructions = "workspace-instructions"
    case memories = "memories"
    case recentTasks = "recent-tasks"
    case workspaceEnvironment = "workspace-environment"
    case taskOutputFolder = "task-output-folder"
    case taskDetails = "task-details"
    case taskInputs = "task-inputs"
    case followUpContext = "follow-up-context"
    case capabilities = "capabilities"
    case browser = "browser"
    case documentReader = "document-reader"
    case astraRunProtocol = "astra-run-protocol"
    case historyLookupRule = "history-lookup-rule"
    case followUpRequest = "follow-up-request"
    case currentTaskReminder = "current-task-reminder"
}

enum PromptContextSectionProviderRegistry {
    static func providerIDs(for mode: PromptAssemblyMode) -> [PromptContextSectionProviderID] {
        switch mode {
        case .initialRun:
            [
                .agentTeam,
                .currentTask,
                .threadState,
                .workspaceInstructions,
                .memories,
                .recentTasks,
                .workspaceEnvironment,
                .taskOutputFolder,
                .taskDetails,
                .taskInputs,
                .capabilities,
                .browser,
                .documentReader,
                .astraRunProtocol,
                .currentTaskReminder
            ]
        case .followUp:
            [
                .followUpIntro,
                .threadState,
                .contextSourceIndex,
                .nativeContinuation,
                .conversationHistory,
                .changedFiles,
                .workspaceInstructions,
                .workspaceEnvironment,
                .taskOutputFolder,
                .followUpContext,
                .taskInputs,
                .capabilities,
                .browser,
                .documentReader,
                .memories,
                .astraRunProtocol,
                .historyLookupRule,
                .followUpRequest
            ]
        }
    }
}

struct PromptContextSectionProviderContext {
    let mode: PromptAssemblyMode
    let task: AgentTask
    let followUpMessage: String
    let runtime: AgentRuntimeID
    let capabilityScope: TaskCapabilityPromptScope
    let ioSnapshot: PromptContextIOSnapshot
    let connectorCredentialExposurePolicy: ConnectorRuntimeProjection.CredentialExposurePolicy?
    /// The profile the launch resolved for `runtime`, when the caller has run
    /// that resolution. `nil` means "resolve it yourself" - never "assume the
    /// static table", which for Copilot is a guess about the installed binary.
    let runtimeCapabilityProfile: AgentRuntimeCapabilityProfile?
    /// The run follows up a request already met (`TaskDeliverableExpectation`);
    /// its prompt treats the original goal as delivered rather than asking for
    /// the artifact again, even when verification stopped at review_needed,
    /// which `originalGoalDelivery` alone does not accept.
    let followsUpDeliveredRequest: Bool

    init(
        mode: PromptAssemblyMode,
        task: AgentTask,
        followUpMessage: String,
        runtime: AgentRuntimeID? = nil,
        capabilityScope: TaskCapabilityPromptScope,
        ioSnapshot: PromptContextIOSnapshot = .empty,
        connectorCredentialExposurePolicy: ConnectorRuntimeProjection.CredentialExposurePolicy? = nil,
        runtimeCapabilityProfile: AgentRuntimeCapabilityProfile? = nil,
        followsUpDeliveredRequest: Bool = false
    ) {
        self.mode = mode
        self.task = task
        self.followUpMessage = followUpMessage
        self.runtime = runtime ?? task.resolvedRuntimeID
        self.capabilityScope = capabilityScope
        self.ioSnapshot = ioSnapshot
        self.connectorCredentialExposurePolicy = connectorCredentialExposurePolicy
        self.runtimeCapabilityProfile = runtimeCapabilityProfile
        self.followsUpDeliveredRequest = followsUpDeliveredRequest
    }
}

struct PromptContextSectionProviderState {
    var includedExactSessionTranscript = false
}

struct PromptContextSnapshotText: Equatable, Sendable {
    var text: String
    var sourcePointers: [PromptContextSourcePointer]
}

struct PromptContextIOSnapshot: Equatable, Sendable {
    var recentConversationTranscript: PromptContextSnapshotText?
    var sessionHistorySummary: PromptContextSnapshotText?

    static let empty = PromptContextIOSnapshot(
        recentConversationTranscript: nil,
        sessionHistorySummary: nil
    )
}

@MainActor
protocol PromptContextSectionProvider {
    var id: PromptContextSectionProviderID { get }

    func appendSections(
        for context: PromptContextSectionProviderContext,
        state: inout PromptContextSectionProviderState,
        to sections: inout [PromptContextSection]
    )
}
