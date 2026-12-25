@testable import ASTRA
import ASTRACore
import Foundation

/// Tests that are not about the project say nothing of it. The app cannot use
/// these: there a configuration without a project does not compile.
extension AgentUtilityRuntimeConfiguration {
    init(
        runtime: AgentRuntimeID = TaskExecutionDefaults.runtime,
        model: String? = nil,
        claudePath: String = RuntimePathResolver.detectClaudePath(),
        copilotPath: String = CopilotCLIRuntime.detectPath(),
        copilotHome: String = CopilotCLIRuntime.channelHome(),
        timeoutSeconds: TimeInterval = AgentUtilityRuntimeConfiguration.defaultTimeoutSeconds,
        providerSettings: AgentRuntimeProviderSettings = AgentRuntimeProviderSettings()
    ) {
        self.init(
            runtime: runtime, model: model, claudePath: claudePath, copilotPath: copilotPath,
            copilotHome: copilotHome, timeoutSeconds: timeoutSeconds, providerSettings: providerSettings,
            project: .asUsual
        )
    }

    static func claude(
        path: String = RuntimePathResolver.detectClaudePath(),
        model: String = TaskExecutionDefaults.model
    ) -> AgentUtilityRuntimeConfiguration {
        .claude(path: path, model: model, project: .asUsual)
    }
}
