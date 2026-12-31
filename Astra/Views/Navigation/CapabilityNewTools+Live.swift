import Foundation
import ASTRACore

extension CapabilityNewTools {
    /// The real ones: a server is started or called, this Mac is searched, and
    /// the agent of the settings writes.
    static let live = CapabilityNewTools(
        checkServer: { await MCPServerCheck().run($0) },
        findProgram: { await CapabilityProgramFinder.path(of: $0) },
        findWriter: { await firstDraftWriter() },
        pause: { try? await Task.sleep(for: .milliseconds(400)) }
    )

    /// Nil when this Mac does not have the program of the agent. Whether it is
    /// signed in, only the call itself can say.
    private static func firstDraftWriter() async -> Writer? {
        let configuration = await firstDraftConfiguration()
        let isInstalled = await Task.detached(priority: .userInitiated) {
            let program = configuration.executablePath(for: configuration.runtime)
            let name = AgentRuntimeAdapterRegistry.descriptor(for: configuration.runtime).executableName
            return !RuntimePathResolver.detectExecutablePath(named: program.isEmpty ? name : program).isEmpty
        }.value
        guard isInstalled else { return nil }
        return { form in
            try await CapabilityFirstDraft(configuration: configuration).write(
                name: form.name, line: form.line, need: form.need, program: form.program
            )
        }
    }

    /// The agent that also writes titles and summaries. No task and no workspace
    /// is open here, so the call starts in an empty folder and sees no project.
    @MainActor
    static func firstDraftConfiguration(
        providerSettings: AgentRuntimeProviderSettings = RuntimeProviderSettingsStore.settings(),
        defaults: UserDefaults = .standard
    ) -> AgentUtilityRuntimeConfiguration {
        var configuration = TaskRoleProfileStore.utilityRuntime(
            for: .summarizer, task: nil, providerSettings: providerSettings, defaults: defaults
        ).configuration
        configuration.project = .containerCanWrite
        return configuration
    }
}
