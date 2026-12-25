import Foundation
import ASTRACore

struct AgentUtilityRuntimeConfiguration: Codable, Equatable {
    static let defaultTimeoutSeconds: TimeInterval = 60

    var runtime: AgentRuntimeID
    private var normalizedModel: String
    var model: String {
        get { normalizedModel }
        set { normalizedModel = RuntimeModelAvailability.normalizedModel(newValue, for: runtime) }
    }
    var timeoutSeconds: TimeInterval
    private var providerSettings: AgentRuntimeProviderSettings
    /// No default: whoever makes a configuration knows, or can ask for, the
    /// task or workspace the call is for (`AgentUtilityProject.of`).
    var project: AgentUtilityProject

    init(
        runtime: AgentRuntimeID = TaskExecutionDefaults.runtime,
        model: String? = nil,
        claudePath: String = RuntimePathResolver.detectClaudePath(),
        copilotPath: String = CopilotCLIRuntime.detectPath(),
        copilotHome: String = CopilotCLIRuntime.channelHome(),
        timeoutSeconds: TimeInterval = AgentUtilityRuntimeConfiguration.defaultTimeoutSeconds,
        providerSettings: AgentRuntimeProviderSettings = AgentRuntimeProviderSettings(),
        project: AgentUtilityProject
    ) {
        var resolvedSettings = providerSettings
        if resolvedSettings.executablePath(for: .claudeCode).isEmpty {
            resolvedSettings.setExecutablePath(claudePath, for: .claudeCode)
        }
        if resolvedSettings.executablePath(for: .copilotCLI).isEmpty {
            resolvedSettings.setExecutablePath(copilotPath, for: .copilotCLI)
        }
        if resolvedSettings.homeDirectory(for: .copilotCLI).isEmpty {
            resolvedSettings.setHomeDirectory(copilotHome, for: .copilotCLI)
        }
        self.runtime = runtime
        self.normalizedModel = RuntimeModelAvailability.normalizedModel(model ?? "", for: runtime)
        self.timeoutSeconds = timeoutSeconds
        self.providerSettings = resolvedSettings
        self.project = project
    }

    /// A configuration saved before `project` existed is still readable. It is
    /// taken as one a container can write until its owner says otherwise.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        runtime = try values.decode(AgentRuntimeID.self, forKey: .runtime)
        normalizedModel = try values.decode(String.self, forKey: .normalizedModel)
        timeoutSeconds = try values.decode(TimeInterval.self, forKey: .timeoutSeconds)
        providerSettings = try values.decode(AgentRuntimeProviderSettings.self, forKey: .providerSettings)
        project = try values.decodeIfPresent(AgentUtilityProject.self, forKey: .project) ?? .containerCanWrite
    }

    var claudePath: String {
        get { providerSettings.executablePath(for: .claudeCode) }
        set { providerSettings.setExecutablePath(newValue, for: .claudeCode) }
    }

    var copilotPath: String {
        get { providerSettings.executablePath(for: .copilotCLI) }
        set { providerSettings.setExecutablePath(newValue, for: .copilotCLI) }
    }

    var copilotHome: String {
        get { providerSettings.homeDirectory(for: .copilotCLI) }
        set { providerSettings.setHomeDirectory(newValue, for: .copilotCLI) }
    }

    func executablePath(for runtime: AgentRuntimeID) -> String {
        providerSettings.executablePath(for: runtime)
    }

    func homeDirectory(for runtime: AgentRuntimeID) -> String {
        providerSettings.homeDirectory(for: runtime)
    }

    static func claude(
        path: String = RuntimePathResolver.detectClaudePath(),
        model: String = TaskExecutionDefaults.model,
        project: AgentUtilityProject
    ) -> AgentUtilityRuntimeConfiguration {
        AgentUtilityRuntimeConfiguration(runtime: .claudeCode, model: model, claudePath: path, project: project)
    }
}

enum AgentUtilityToolMode: Equatable {
    case none
    case readOnly
    case supervision
}

struct AgentUtilityRunResult: Equatable {
    var exitCode: Int
    var output: String
    var error: String

    /// Human-readable reason for a non-zero exit. CLI failures often land on
    /// stdout (e.g. Claude's "API Error: Usage credits required for 1M
    /// context"), so an empty stderr must not erase the reason.
    var failureDetail: String {
        let trimmedError = error.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedError.isEmpty { return String(trimmedError.prefix(300)) }
        let trimmedOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedOutput.isEmpty ? "The provider produced no output." : String(trimmedOutput.suffix(300))
    }
}

struct AgentUtilityLaunchPlan: Equatable {
    var process: AgentRuntimeProcessLaunchPlan
    var providerHomeDirectory: String
    var permissionPolicy: PermissionPolicy
    var timeoutSeconds: TimeInterval
    var sharedStateKey: AgentRuntimeSharedStateKey? = nil

    init(
        process: AgentRuntimeProcessLaunchPlan,
        providerHomeDirectory: String,
        permissionPolicy: PermissionPolicy,
        timeoutSeconds: TimeInterval,
        sharedStateKey: AgentRuntimeSharedStateKey? = nil
    ) {
        self.process = process
        self.providerHomeDirectory = providerHomeDirectory
        self.permissionPolicy = permissionPolicy
        self.timeoutSeconds = timeoutSeconds
        self.sharedStateKey = sharedStateKey
    }
}

enum AgentUtilityRuntimeRunner {
    static func runPrompt(
        _ prompt: String,
        workspacePath: String,
        configuration: AgentUtilityRuntimeConfiguration,
        toolMode: AgentUtilityToolMode = .none,
        project use: AgentUtilityProjectUse
    ) async -> AgentUtilityRunResult {
        if toolMode == .supervision,
           let reason = ClaudeCodeUtilityLaunchPolicy.investigationUnavailableReason(for: configuration.runtime) {
            return .init(exitCode: -1, output: "", error: reason)
        }
        let adapter = AgentRuntimeAdapterRegistry.adapter(for: configuration.runtime)
        // An investigation already starts in an empty folder of its own.
        guard configuration.project == .containerCanWrite, toolMode != .supervision else {
            return await adapter.runUtilityPrompt(
                prompt, workspacePath: workspacePath, configuration: configuration, toolMode: toolMode
            )
        }

        var configuration = configuration
        var prompt = prompt
        if use == .unused || workspacePath.isEmpty {
            configuration.project = .leftOut
        } else if configuration.runtime == .copilotCLI {
            // Copilot has no switch, but it takes nothing from an added folder.
            configuration.project = .addedFolder(workspacePath)
            prompt += "\n\nThe project is in the folder \(workspacePath), which you may read."
        } else {
            // Antigravity and Cursor have no switch and still read it here.
            prompt += await ContainerTaskProjectSettings.missingInstructions(
                runtime: configuration.runtime, workspacePath: workspacePath
            )
            return await adapter.runUtilityPrompt(
                prompt, workspacePath: workspacePath, configuration: configuration, toolMode: toolMode
            )
        }
        return await AgentUtilityLaunchFolder.withEmpty { [prompt, configuration] folder in
            await adapter.runUtilityPrompt(
                prompt, workspacePath: folder, configuration: configuration, toolMode: toolMode
            )
        }
    }
}
