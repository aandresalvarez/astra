import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
import ASTRACore

private func makeAgentRuntimeAdapterContainer() throws -> ModelContainer {
    let schema = ASTRASchema.current
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    return try ModelContainer(for: schema, migrationPlan: ASTRAMigrationPlan.self, configurations: [config])
}

@Suite("Agent Runtime Adapters", .serialized)
struct AgentRuntimeAdapterTests {
    @Test("Every runtime has one registered adapter")
    func everyRuntimeHasOneRegisteredAdapter() {
        let registeredIDs = AgentRuntimeAdapterRegistry.runtimeIDs

        #expect(Set(registeredIDs) == Set(AgentRuntimeAdapterRegistry.descriptors.map(\.id)))
        #expect(registeredIDs.count == AgentRuntimeAdapterRegistry.allAdapters.count)
        #expect(AgentRuntimeAdapterRegistry.registrationIssues.isEmpty)

        for runtime in registeredIDs {
            let adapter = AgentRuntimeAdapterRegistry.adapter(for: runtime)

            #expect(adapter.id == runtime)
            #expect(adapter.descriptor.id == runtime)
            #expect(adapter.readinessCheckID.isEmpty == false)
        }
    }

    @Test("Claude Code registry default model is pinned")
    func claudeCodeDefaultModelIsPinned() {
        #expect(AgentRuntimeAdapterRegistry.defaultModel(for: .claudeCode) == "claude-sonnet-4-6")
    }

    @Test("Adapter catalogs can be composed without the global provider list")
    func adapterCatalogsCanBeComposedWithoutGlobalProviderList() throws {
        let catalog = AgentRuntimeAdapterCatalog(providers: [
            StaticAgentRuntimeAdapterProvider(
                providerID: "test-copilot-provider",
                runtimeAdapters: [CopilotCLIRuntimeAdapter()]
            )
        ])
        let futureRuntime = try #require(AgentRuntimeID(rawValue: "future_cli"))

        #expect(catalog.runtimeIDs == [.copilotCLI])
        #expect(catalog.registrationIssues.isEmpty)
        #expect(catalog.hasAdapter(for: .copilotCLI))
        #expect(catalog.hasAdapter(for: .claudeCode) == false)
        #expect(catalog.registeredRuntime(rawValue: AgentRuntimeID.claudeCode.rawValue, fallback: .copilotCLI) == .copilotCLI)
        #expect(catalog.descriptor(for: futureRuntime).defaultModel == "default")
        #expect(catalog.descriptor(for: futureRuntime).defaultModels == ["default"])
        #expect(catalog.supportsAstraRunProtocol(for: futureRuntime) == false)
        #expect(catalog.supportsNativeContinuation(for: futureRuntime) == false)
    }

    @Test("Registry exposes typed runtime adapter boundaries")
    @MainActor
    func registryExposesTypedRuntimeAdapterBoundaries() {
        let runtime = AgentRuntimeID.copilotCLI
        let adapter = AgentRuntimeAdapterRegistry.adapter(for: runtime)
        let descriptorReadiness = AgentRuntimeAdapterRegistry.descriptorReadiness(for: runtime)
        let policyRenderer = AgentRuntimeAdapterRegistry.policyRenderer(for: runtime)
        let processLauncher = AgentRuntimeAdapterRegistry.processLauncher(for: runtime)
        let processParser = AgentRuntimeAdapterRegistry.processEventParser(for: runtime)
        let workerRecorder = AgentRuntimeAdapterRegistry.workerEventRecorder(for: runtime)
        let utilityRuntime = AgentRuntimeAdapterRegistry.utilityRuntime(for: runtime)
        let postRunDiagnostics = AgentRuntimeAdapterRegistry.postRunDiagnostics(for: runtime)

        #expect(descriptorReadiness.id == adapter.id)
        #expect(descriptorReadiness.descriptor == adapter.descriptor)
        #expect(policyRenderer.policyAdapter(runtimeCapabilities: .conservative).providerID == runtime)
        #expect(processLauncher.launchSettings(configuration: AgentRuntimeConfiguration()).homeDirectory == CopilotCLIRuntime.channelHome())
        #expect(processParser.parseProcessEvents(line: #"{"type":"agent.message.delta","data":{"text":"hello"}}"#, parsesJSONLines: true).isEmpty == false)
        #expect(workerRecorder.recordsStreamTelemetry == adapter.recordsStreamTelemetry)
        #expect(postRunDiagnostics.manualCompletionPayload(phase: "run") == adapter.manualCompletionPayload(phase: "run"))
        _ = utilityRuntime
    }

    @Test("Adapter catalogs report duplicate provider registrations")
    func adapterCatalogsReportDuplicateProviderRegistrations() {
        let catalog = AgentRuntimeAdapterCatalog(providers: [
            StaticAgentRuntimeAdapterProvider(
                providerID: "primary-claude-provider",
                runtimeAdapters: [ClaudeCodeRuntimeAdapter()]
            ),
            StaticAgentRuntimeAdapterProvider(
                providerID: "duplicate-claude-provider",
                runtimeAdapters: [
                    ClaudeCodeRuntimeAdapter(),
                    CopilotCLIRuntimeAdapter()
                ]
            )
        ])

        #expect(catalog.runtimeIDs == [.claudeCode, .copilotCLI])
        #expect(catalog.registrationIssues == [
            AgentRuntimeAdapterRegistrationIssue(
                runtimeID: .claudeCode,
                providerID: "duplicate-claude-provider",
                message: "Runtime 'claude_code' is already registered by provider 'primary-claude-provider'."
            )
        ])
    }

    @Test("Shared launch state release is awaited before returning")
    func sharedLaunchStateReleaseIsAwaitedBeforeReturning() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let runnerURL = repoRoot
            .appendingPathComponent("Astra")
            .appendingPathComponent("Services")
            .appendingPathComponent("Runtime")
            .appendingPathComponent("AgentRuntimeProcessRunner.swift")
        let source = try String(contentsOf: runnerURL, encoding: .utf8)

        for result in ["blockedResult", "result"] {
            let synchronousReturn = #"await releaseWriterIfStopped\(writerLease\)\s+return "# + result
            #expect(source.range(of: synchronousReturn, options: .regularExpression) != nil)
        }
        let release = try #require(source.components(separatedBy: "private func releaseWriterIfStopped").last)
            .components(separatedBy: "private func runProcess")[0]
        #expect(release.contains("await AgentRuntimeSharedStateGate.shared.release(lease)"))
        #expect(!release.contains("Task {"))
    }

    @Test("SSH launch presence helper avoids loading full connection payloads")
    func sshLaunchPresenceHelperAvoidsLoadingFullConnectionPayloads() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let runnerURL = repoRoot
            .appendingPathComponent("Astra")
            .appendingPathComponent("Services")
            .appendingPathComponent("Runtime")
            .appendingPathComponent("AgentRuntimeProcessRunner.swift")
        let source = try String(contentsOf: runnerURL, encoding: .utf8)
        let signature = "static func hasWorkspaceSSHConnections(for task: AgentTask) -> Bool"
        let marker = "    /// Namespace invariant"
        let signatureRange = try #require(source.range(of: signature))
        let markerRange = try #require(source[signatureRange.upperBound...].range(of: marker))
        let helperSource = source[signatureRange.lowerBound..<markerRange.lowerBound]

        #expect(helperSource.contains("SSHConnectionManager.hasStoredConnections"))
        #expect(!helperSource.contains("SSHConnectionManager.load"))
    }

    @Test("Adapters own model cache storage keys")
    func adaptersOwnModelCacheStorageKeys() {
        let claude = AgentRuntimeAdapterRegistry.adapter(for: .claudeCode)
        let copilot = AgentRuntimeAdapterRegistry.adapter(for: .copilotCLI)
        let antigravity = AgentRuntimeAdapterRegistry.adapter(for: .antigravityCLI)
        let codex = AgentRuntimeAdapterRegistry.adapter(for: .codexCLI)
        let cursor = AgentRuntimeAdapterRegistry.adapter(for: .cursorCLI)
        let openCode = AgentRuntimeAdapterRegistry.adapter(for: .openCodeCLI)

        #expect(claude.availableModelsStorageKey == AppStorageKeys.claudeAvailableModels)
        #expect(claude.modelsCheckedAtStorageKey == AppStorageKeys.claudeModelsCheckedAt)
        #expect(copilot.availableModelsStorageKey == AppStorageKeys.copilotAvailableModels)
        #expect(copilot.modelsCheckedAtStorageKey == AppStorageKeys.copilotModelsCheckedAt)
        #expect(antigravity.descriptor.defaultModels.contains("Gemini 3.5 Flash (Low)"))
        #expect(antigravity.descriptor.defaultModel != "default")
        #expect(codex.descriptor.executableName == "codex")
        #expect(codex.descriptor.defaultModels.first == "gpt-5.5")
        #expect(cursor.descriptor.executableName == "cursor-agent")
        #expect(cursor.descriptor.defaultModels.first == "composer-2.5-fast")
        #expect(openCode.descriptor.executableName == "opencode")
        #expect(openCode.descriptor.defaultModels.first == "opencode/big-pickle")
        #expect(Set(AgentRuntimeAdapterRegistry.allAdapters.map(\.availableModelsStorageKey)).count == AgentRuntimeAdapterRegistry.allAdapters.count)
        #expect(Set(AgentRuntimeAdapterRegistry.allAdapters.map(\.modelsCheckedAtStorageKey)).count == AgentRuntimeAdapterRegistry.allAdapters.count)
    }

    @Test("Adapters own sandbox home-state contracts")
    func adaptersOwnSandboxHomeStateContracts() throws {
        let expectedInherited: [AgentRuntimeID: [String]] = [
            .claudeCode: [".claude", ".claude.json", "Library/Application Support/Claude"],
            .copilotCLI: [".copilot", "Library/Caches/copilot"],
            .antigravityCLI: [".antigravity", ".gemini"],
            .codexCLI: [".codex"],
            .cursorCLI: [".cursor"],
            .openCodeCLI: [".config/opencode", ".cache/opencode", ".local/share/opencode", ".local/state/opencode"]
        ]

        #expect(Set(expectedInherited.keys) == Set(AgentRuntimeAdapterRegistry.runtimeIDs))
        for runtime in AgentRuntimeAdapterRegistry.runtimeIDs {
            let access = AgentRuntimeAdapterRegistry.homeStateAccess(for: runtime)
            let expected = try #require(expectedInherited[runtime])
            #expect(access.inheritedHomeWritableRelativePaths == expected)
            #expect(!access.isEmpty)
            for relativePath in access.explicitHomeWritableRelativePaths + access.inheritedHomeWritableRelativePaths {
                #expect(!relativePath.hasPrefix("/"))
                #expect(!relativePath.contains("\n"))
            }
        }

        let futureRuntime = try #require(AgentRuntimeID(rawValue: "future_cli"))
        #expect(AgentRuntimeAdapterRegistry.homeStateAccess(for: futureRuntime).isEmpty)
    }

    @Test("Launch plan enrichments preserve execution environment metadata")
    func launchPlanEnrichmentsPreserveExecutionEnvironmentMetadata() {
        let mount = ExecutionEnvironmentMount(
            hostPath: "/tmp/astra-workspace",
            containerPath: "/workspace",
            access: .readWrite,
            role: .workspace
        )
        let mapper = ExecutionEnvironmentPathMapper(mounts: [mount])
        let environment = WorkspaceExecutionEnvironment(
            id: "test-docker-workspace",
            kind: .dockerImage,
            displayName: "Test Docker Workspace",
            image: "astra-test:latest",
            providerPlacement: .host,
            mounts: [mount]
        )
        let plan = AgentRuntimeProcessLaunchPlan(
            runtime: .codexCLI,
            executablePath: "/opt/homebrew/bin/codex",
            arguments: ["--skip-git-repo-check", "run"],
            currentDirectory: "/tmp/astra-workspace",
            environment: ["HOME": "/tmp/astra-home"],
            browserShimDirectory: nil,
            providerVersion: nil,
            parsesJSONLines: true,
            sandboxReadablePaths: ["/tmp/astra-readable"],
            commandPlannedFields: ["supports_allow_all_paths": "true"],
            pathMapper: mapper,
            executionEnvironment: environment
        )
        let gitContext = GitCredentialSandboxContext(
            readablePaths: ["/tmp/astra-gitconfig"],
            writablePaths: ["/tmp/astra-external-gitdir"],
            transports: [.ssh],
            diagnostics: []
        )

        let enriched = plan.addingGitCredentialContext(gitContext)

        #expect(enriched.pathMapper == mapper)
        #expect(enriched.executionEnvironment == environment)
        #expect(enriched.sandboxHomeStateAccess == plan.sandboxHomeStateAccess)
        #expect(enriched.sandboxReadablePaths.contains("/tmp/astra-gitconfig"))
        #expect(!enriched.arguments.contains("sandbox_permissions=[\"disk-full-read-access\"]"))
        #expect(enriched.commandPlannedFields["git_provider_native_read_access"] == nil)
    }

    @Test("Registry rejects unregistered provider IDs without losing the raw value")
    @MainActor
    func registryRejectsUnregisteredProviderIDsWithoutLosingRawValue() throws {
        let futureRuntime = try #require(AgentRuntimeID(rawValue: "future_cli"))
        let workspace = Workspace(name: "Future", primaryPath: "/tmp/astra-future")
        let task = AgentTask(
            title: "Future",
            goal: "Use future provider",
            workspace: workspace,
            runtime: futureRuntime
        )
        let configuration = AgentRuntimeConfiguration(defaultRuntimeID: .copilotCLI)
        let fallbackDescriptor = AgentRuntimeAdapterRegistry.descriptor(for: futureRuntime)

        #expect(futureRuntime.rawValue == "future_cli")
        #expect(AgentRuntimeAdapterRegistry.adapterIfRegistered(for: futureRuntime) == nil)
        #expect(fallbackDescriptor.id == futureRuntime)
        #expect(fallbackDescriptor.executableName == "future_cli")
        #expect(configuration.selectedRuntime(for: task) == .copilotCLI)
    }

    @Test("Adapters select provider scoped cached model JSON")
    func adaptersSelectProviderScopedCachedModelJSON() {
        let futureRuntime = AgentRuntimeID(rawValue: "future_cli")!
        let cache = RuntimeModelAvailabilityCache(rawSnapshots: [
            .claudeCode: "claude-cache",
            .copilotCLI: "copilot-cache",
            futureRuntime: "future-cache"
        ])

        #expect(cache.rawSnapshot(for: .claudeCode) == "claude-cache")
        #expect(cache.rawSnapshot(for: .copilotCLI) == "copilot-cache")
        #expect(cache.rawSnapshot(for: futureRuntime) == "future-cache")
    }

    @Test("Adapters preserve policy and budget wiring")
    func adaptersPreservePolicyAndBudgetWiring() {
        let claude = AgentRuntimeAdapterRegistry.adapter(for: .claudeCode)
        let copilot = AgentRuntimeAdapterRegistry.adapter(for: .copilotCLI)
        let antigravity = AgentRuntimeAdapterRegistry.adapter(for: .antigravityCLI)
        let codex = AgentRuntimeAdapterRegistry.adapter(for: .codexCLI)
        let cursor = AgentRuntimeAdapterRegistry.adapter(for: .cursorCLI)
        let openCode = AgentRuntimeAdapterRegistry.adapter(for: .openCodeCLI)
        let permissiveCapabilities = AgentRuntimePolicyCapabilities(
            copilotCLI: CopilotCLICapabilities(helpText: "--output-format --no-ask-user --allow-all")
        )
        let copilotPolicyAdapter = copilot.policyAdapter(runtimeCapabilities: permissiveCapabilities) as? CopilotPolicyAdapter

        #expect(claude.policyAdapter(runtimeCapabilities: .conservative).providerID == .claudeCode)
        #expect(copilot.policyAdapter(runtimeCapabilities: .conservative).providerID == .copilotCLI)
        #expect(antigravity.policyAdapter(runtimeCapabilities: .conservative).providerID == .antigravityCLI)
        #expect(codex.policyAdapter(runtimeCapabilities: .conservative).providerID == .codexCLI)
        #expect(cursor.policyAdapter(runtimeCapabilities: .conservative).providerID == .cursorCLI)
        #expect(openCode.policyAdapter(runtimeCapabilities: .conservative).providerID == .openCodeCLI)
        #expect(copilotPolicyAdapter?.capabilities.supportsAllowAll == true)
        #expect(copilotPolicyAdapter?.capabilities.supportsOutputFormatJSON == true)
        #expect(claude.budgetProfile == AgentRuntimeBudgetProfile.profile(for: .claudeCode))
        #expect(copilot.budgetProfile == AgentRuntimeBudgetProfile.profile(for: .copilotCLI))
        #expect(antigravity.budgetProfile == AgentRuntimeBudgetProfile.profile(for: .antigravityCLI))
        #expect(codex.budgetProfile == AgentRuntimeBudgetProfile.profile(for: .codexCLI))
        #expect(cursor.budgetProfile == AgentRuntimeBudgetProfile.profile(for: .cursorCLI))
        #expect(openCode.budgetProfile == AgentRuntimeBudgetProfile.profile(for: .openCodeCLI))
        #expect(claude.budgetProfile.launchOverheadTokens == 120_000)
        #expect(copilot.budgetProfile.launchOverheadTokens == 0)
        #expect(antigravity.budgetProfile.launchOverheadTokens == 0)
        #expect(codex.budgetProfile.launchOverheadTokens == 0)
        #expect(cursor.budgetProfile.launchOverheadTokens == 0)
        #expect(openCode.budgetProfile.launchOverheadTokens == 0)
    }

    @Test("Adapters own CLI install planning")
    func adaptersOwnCLIInstallPlanning() {
        let claudePlan = AgentRuntimeAdapterRegistry
            .adapter(for: .claudeCode)
            .installPlan { binary in binary == "npm" ? "/opt/homebrew/bin/npm" : "" }
        let copilotPlan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .installPlan { binary in binary == "brew" ? "/opt/homebrew/bin/brew" : "" }
        let antigravityPlan = AgentRuntimeAdapterRegistry
            .adapter(for: .antigravityCLI)
            .installPlan { binary in binary == "bash" ? "/bin/bash" : "" }

        #expect(claudePlan?.runtime == .claudeCode)
        #expect(claudePlan?.displayCommand == "npm install -g @anthropic-ai/claude-code")
        #expect(copilotPlan?.runtime == .copilotCLI)
        #expect(copilotPlan?.displayCommand == "brew install copilot-cli")
        #expect(antigravityPlan == nil)
        let antigravity = AgentRuntimeAdapterRegistry.descriptor(for: .antigravityCLI)
        #expect(antigravity.installHint.contains("official Google Antigravity CLI setup docs"))
        #expect(antigravity.installHint.contains("curl") == false)
        #expect(antigravity.installHint.contains("| bash") == false)
    }

    @Test("Adapters own session lifecycle policy")
    @MainActor
    func adaptersOwnSessionLifecyclePolicy() {
        let workspace = Workspace(name: "Adapter", primaryPath: "/tmp/astra-adapter")
        let task = AgentTask(
            title: "Lifecycle",
            goal: "Say hi",
            workspace: workspace,
            runtime: .claudeCode
        )
        let configuration = AgentRuntimeConfiguration(
            claudePath: "/tmp/claude",
            copilotPath: "/tmp/copilot",
            copilotHome: "/tmp/copilot-home"
        )
        let claude = AgentRuntimeAdapterRegistry.adapter(for: .claudeCode)
        let copilot = AgentRuntimeAdapterRegistry.adapter(for: .copilotCLI)
        let antigravity = AgentRuntimeAdapterRegistry.adapter(for: .antigravityCLI)
        let cursor = AgentRuntimeAdapterRegistry.adapter(for: .cursorCLI)
        let openCode = AgentRuntimeAdapterRegistry.adapter(for: .openCodeCLI)

        #expect(claude.launchSettings(configuration: configuration).executablePath == "/tmp/claude")
        #expect(copilot.launchSettings(configuration: configuration).homeDirectory == "/tmp/copilot-home")
        #expect(claude.recordsStreamTelemetry == false)
        #expect(copilot.recordsStreamTelemetry)
        #expect(antigravity.recordsStreamTelemetry == false)
        #expect(cursor.recordsStreamTelemetry)
        #expect(openCode.recordsStreamTelemetry)
        #expect(claude.recordsInferredFileChanges == false)
        #expect(copilot.recordsInferredFileChanges)
        #expect(antigravity.recordsInferredFileChanges)
        #expect(cursor.recordsInferredFileChanges)
        #expect(openCode.recordsInferredFileChanges)
        #expect(claude.descriptor.supportsNativeContinuation)
        #expect(AgentRuntimeAdapterRegistry.supportsNativeContinuation(for: .claudeCode))
        #expect(copilot.descriptor.supportsNativeContinuation)
        #expect(AgentRuntimeAdapterRegistry.supportsNativeContinuation(for: .copilotCLI))
        #expect(antigravity.descriptor.supportsNativeContinuation)
        #expect(AgentRuntimeAdapterRegistry.supportsNativeContinuation(for: .antigravityCLI))
        #expect(cursor.descriptor.supportsNativeContinuation)
        #expect(AgentRuntimeAdapterRegistry.supportsNativeContinuation(for: .cursorCLI))
        #expect(openCode.descriptor.supportsNativeContinuation)
        #expect(AgentRuntimeAdapterRegistry.supportsNativeContinuation(for: .openCodeCLI))

        #expect(claude.shouldCheckWorkspaceDirectory(phase: "resume") == false)
        #expect(copilot.shouldCheckWorkspaceDirectory(phase: "resume"))
        #expect(antigravity.shouldCheckWorkspaceDirectory(phase: "resume"))
        #expect(cursor.shouldCheckWorkspaceDirectory(phase: "resume"))
        #expect(openCode.shouldCheckWorkspaceDirectory(phase: "resume"))
        #expect(claude.shouldPrepareIsolation(phase: "resume") == false)
        #expect(copilot.shouldPrepareIsolation(phase: "resume"))
        #expect(antigravity.shouldPrepareIsolation(phase: "resume"))
        #expect(cursor.shouldPrepareIsolation(phase: "resume"))
        #expect(openCode.shouldPrepareIsolation(phase: "resume"))
        #expect(claude.shouldValidateSuccessfulRun(phase: "resume") == false)
        #expect(copilot.shouldValidateSuccessfulRun(phase: "resume"))
        #expect(antigravity.shouldValidateSuccessfulRun(phase: "resume"))
        #expect(cursor.shouldValidateSuccessfulRun(phase: "resume"))
        #expect(openCode.shouldValidateSuccessfulRun(phase: "resume"))
        #expect(claude.performsPostRunFollowUps(phase: "run"))
        #expect(copilot.performsPostRunFollowUps(phase: "run") == false)
        #expect(antigravity.performsPostRunFollowUps(phase: "run") == false)
        #expect(cursor.performsPostRunFollowUps(phase: "run") == false)
        #expect(openCode.performsPostRunFollowUps(phase: "run") == false)

        #expect(claude.defaultStartEventPayload(task: task) == "Agent started working on: Say hi")
        #expect(copilot.defaultStartEventPayload(task: task) == "Copilot started working on: Say hi")
        #expect(antigravity.defaultStartEventPayload(task: task) == "Antigravity started working on: Say hi")
        #expect(cursor.defaultStartEventPayload(task: task) == "Cursor started working on: Say hi")
        #expect(openCode.defaultStartEventPayload(task: task) == "OpenCode started working on: Say hi")
        #expect(claude.sessionTurnMessage(
            task: task,
            promptOverride: "prompt",
            startPayload: "start",
            sessionMessage: "message",
            phase: "resume"
        ) == "message")
        #expect(copilot.sessionTurnMessage(
            task: task,
            promptOverride: "prompt",
            startPayload: "start",
            sessionMessage: "message",
            phase: "resume"
        ) == "start")
        #expect(antigravity.sessionTurnMessage(
            task: task,
            promptOverride: "prompt",
            startPayload: "start",
            sessionMessage: "message",
            phase: "resume"
        ) == "start")
        #expect(openCode.sessionTurnMessage(
            task: task,
            promptOverride: "prompt",
            startPayload: "start",
            sessionMessage: "message",
            phase: "resume"
        ) == "start")
    }

    @Test("Non-native-continuation adapters prefer sessionMessage for connector preflight context")
    @MainActor
    func nonNativeContinuationAdaptersPreferSessionMessageForConnectorPreflight() {
        let workspace = Workspace(name: "Preflight", primaryPath: "/tmp/astra-preflight")
        let task = AgentTask(
            title: "Preflight",
            goal: "Use attached file",
            workspace: workspace,
            runtime: .copilotCLI
        )
        let copilot = AgentRuntimeAdapterRegistry.adapter(for: .copilotCLI)
        let antigravity = AgentRuntimeAdapterRegistry.adapter(for: .antigravityCLI)
        let cursor = AgentRuntimeAdapterRegistry.adapter(for: .cursorCLI)
        let openCode = AgentRuntimeAdapterRegistry.adapter(for: .openCodeCLI)
        let codex = AgentRuntimeAdapterRegistry.adapter(for: .codexCLI)
        let claude = AgentRuntimeAdapterRegistry.adapter(for: .claudeCode)

        let sessionMessage = "update the runbook\n\nAttached files:\n- /tmp/astra_paste_AF9F4AD3.txt"
        let truncatedPrompt = "update the runbook\n\nAttached files:\n- /tmp/astra_paste_AF9"
        let startPayload = "Copilot started working on: Use attached file"

        for adapter in [copilot, antigravity, cursor, openCode, codex] {
            let result = adapter.connectorPreflightContextText(
                task: task,
                promptOverride: truncatedPrompt,
                startPayload: startPayload,
                sessionMessage: sessionMessage,
                phase: "resume"
            )
            #expect(
                result == sessionMessage,
                "\(adapter.id) should prefer sessionMessage over truncated promptOverride"
            )
        }

        let claudeResult = claude.connectorPreflightContextText(
            task: task,
            promptOverride: truncatedPrompt,
            startPayload: startPayload,
            sessionMessage: sessionMessage,
            phase: "resume"
        )
        #expect(claudeResult == sessionMessage)
    }

    @Test("Non-native-continuation adapters fall back to promptOverride when sessionMessage is nil")
    @MainActor
    func nonNativeContinuationAdaptersFallBackToPromptOverride() {
        let workspace = Workspace(name: "Preflight", primaryPath: "/tmp/astra-preflight")
        let task = AgentTask(
            title: "Preflight",
            goal: "Run initial task",
            workspace: workspace,
            runtime: .copilotCLI
        )
        let copilot = AgentRuntimeAdapterRegistry.adapter(for: .copilotCLI)
        let antigravity = AgentRuntimeAdapterRegistry.adapter(for: .antigravityCLI)
        let cursor = AgentRuntimeAdapterRegistry.adapter(for: .cursorCLI)
        let openCode = AgentRuntimeAdapterRegistry.adapter(for: .openCodeCLI)
        let codex = AgentRuntimeAdapterRegistry.adapter(for: .codexCLI)

        let promptOverride = "full initial prompt text"
        let startPayload = "Copilot started working on: Run initial task"

        for adapter in [copilot, antigravity, cursor, openCode, codex] {
            let result = adapter.connectorPreflightContextText(
                task: task,
                promptOverride: promptOverride,
                startPayload: startPayload,
                sessionMessage: nil,
                phase: "run"
            )
            #expect(
                result == promptOverride,
                "\(adapter.id) should fall back to promptOverride when sessionMessage is nil"
            )
        }
    }

    @Test("Non-native-continuation adapters fall back to startPayload when both are nil")
    @MainActor
    func nonNativeContinuationAdaptersFallBackToStartPayload() {
        let workspace = Workspace(name: "Preflight", primaryPath: "/tmp/astra-preflight")
        let task = AgentTask(
            title: "Preflight",
            goal: "Run initial task",
            workspace: workspace,
            runtime: .copilotCLI
        )
        let copilot = AgentRuntimeAdapterRegistry.adapter(for: .copilotCLI)

        let startPayload = "Copilot started working on: Run initial task"

        let result = copilot.connectorPreflightContextText(
            task: task,
            promptOverride: nil,
            startPayload: startPayload,
            sessionMessage: nil,
            phase: "run"
        )
        #expect(result == startPayload)
    }

    @Test("Adapters expose one providerRuntimeMessages value backing every diagnostic-copy accessor")
    @MainActor
    func adaptersExposeOneProviderRuntimeMessagesValueBackingDiagnosticCopy() {
        let task = AgentTask(title: "Diagnostics", goal: "Say hi")
        let claude = AgentRuntimeAdapterRegistry.adapter(for: .claudeCode)

        // Claude renders generic "Agent"/"Follow-up" copy that varies by
        // phase, and reports the resolved executable path (unlike the
        // install/auth hint every CLI-style adapter below reports).
        #expect(claude.missingExecutableAuditReason() == "provider_cli_not_found")
        #expect(claude.missingExecutableStopReason() == "missing_claude")
        #expect(claude.missingExecutableMessage(executablePath: "/tmp/claude") == "Claude Code CLI not found at '/tmp/claude'. Check Settings.")
        #expect(claude.manualCompletionPayload(phase: "run") == "Agent finished.")
        #expect(claude.manualCompletionPayload(phase: "resume") == "Follow-up completed.")
        #expect(claude.failurePayloadPrefix(phase: "run", exitCode: 2) == "Agent exited with code 2.")
        #expect(claude.failurePayloadPrefix(phase: "resume", exitCode: 2) == "Follow-up failed (exit 2).")
        #expect(claude.timeoutPayload(phase: "resume", timeoutSeconds: 12) == "Resume idle timeout - no output for 12s. Process killed.")
        #expect(claude.maxTurnsPayload(phase: "resume", task: task) == "Max turns reached (\(task.maxTurns)) during resume. Process killed.")

        // Every CLI-style adapter renders its own provider name and ignores
        // phase for completion/failure copy (pre-collapse behavior, since
        // ProviderMessages ignores phase once a provider name is supplied).
        // Only Antigravity varies timeout/max-turns copy by the live phase;
        // Copilot, Codex, Cursor, and OpenCode always render as `.run`.
        // Copilot and Antigravity use a longer name in the missing-executable
        // hint than in their other diagnostic copy, matching pre-collapse
        // adapters exactly.
        let cliAdapters: [(
            runtime: AgentRuntimeID, auditReason: String, stopReason: String,
            missingExecutableMessage: String, name: String, variesTimeoutByPhase: Bool
        )] = [
            (.copilotCLI, "copilot_cli_not_found", "missing_copilot",
             "GitHub Copilot CLI not found. Install with `brew install copilot-cli` or `npm install -g @github/copilot`, then authenticate with `copilot`.",
             "Copilot", false),
            (.antigravityCLI, "antigravity_cli_not_found", "missing_antigravity",
             "Google Antigravity CLI not found. Install it from the official setup docs, then run `agy` once to authenticate.",
             "Antigravity", true),
            (.codexCLI, "codex_cli_not_found", "missing_codex",
             "Codex CLI not found. Install Codex CLI, then authenticate with `codex login`.",
             "Codex", false),
            (.cursorCLI, "cursor_cli_not_found", "missing_cursor",
             "Cursor CLI not found. Install Cursor CLI, then authenticate with `cursor-agent login`.",
             "Cursor", false),
            (.openCodeCLI, "opencode_cli_not_found", "missing_opencode",
             "OpenCode CLI not found. Install OpenCode, then authenticate with `opencode auth login`.",
             "OpenCode", false)
        ]
        for entry in cliAdapters {
            let adapter = AgentRuntimeAdapterRegistry.adapter(for: entry.runtime)
            #expect(adapter.missingExecutableAuditReason() == entry.auditReason)
            #expect(adapter.missingExecutableStopReason() == entry.stopReason)
            #expect(adapter.missingExecutableMessage(executablePath: "/tmp/x") == entry.missingExecutableMessage)
            #expect(adapter.defaultStartEventPayload(task: task) == "\(entry.name) started working on: Say hi")
            #expect(adapter.manualCompletionPayload(phase: "resume") == "\(entry.name) finished.")
            #expect(adapter.failurePayloadPrefix(phase: "resume", exitCode: 3) == "\(entry.name) exited with code 3.")
            let expectedTimeoutLabel = entry.variesTimeoutByPhase ? "Resume" : "Task"
            #expect(adapter.timeoutPayload(phase: "resume", timeoutSeconds: 12) == "\(expectedTimeoutLabel) idle timeout - no output for 12s. Process killed.")
            let expectedMaxTurnsSuffix = entry.variesTimeoutByPhase ? " during resume" : ""
            #expect(adapter.maxTurnsPayload(phase: "resume", task: task) == "Max turns reached (\(task.maxTurns))\(expectedMaxTurnsSuffix). Process killed.")
            #expect(adapter.sessionTurnMessage(
                task: task, promptOverride: "prompt", startPayload: "start", sessionMessage: "message", phase: "resume"
            ) == "start")
        }
    }

    @Test("Adapter readiness check IDs match service reports")
    func adapterReadinessCheckIDsMatchServiceReports() async {
        let runner = StubBinaryRunner()
        await runner.setResponse(
            forKey: "/opt/claude --version",
            result: RunResult(outcome: .exited(code: 0), stdout: "Claude 1.0\n", stderr: "")
        )
        await runner.setResponse(
            forKey: "/opt/claude auth status",
            result: RunResult(outcome: .exited(code: 0), stdout: #"{"loggedIn":true}"#, stderr: "")
        )
        await runner.setResponse(
            forKey: "/opt/copilot --version",
            result: RunResult(outcome: .exited(code: 0), stdout: "copilot 1.0\n", stderr: "")
        )
        await runner.setResponse(
            forKey: "/opt/agy --version",
            result: RunResult(outcome: .exited(code: 0), stdout: "1.0.2\n", stderr: "")
        )
        await runner.setResponse(
            forKey: "/opt/agy --print Reply with ASTRA_READY only. --print-timeout 30s --sandbox",
            result: RunResult(outcome: .exited(code: 0), stdout: "ASTRA_READY\n", stderr: "")
        )
        await runner.setResponse(
            forKey: "/opt/codex --version",
            result: RunResult(outcome: .exited(code: 0), stdout: "codex-cli 1.0\n", stderr: "")
        )
        await runner.setResponse(
            forKey: "/opt/cursor-agent --version",
            result: RunResult(outcome: .exited(code: 0), stdout: "2026.06.04-5fd875e\n", stderr: "")
        )

        let service = RuntimeReadinessService(
            runner: runner,
            detectExecutable: { binary in
                switch binary {
                case "claude": "/opt/claude"
                case "copilot": "/opt/copilot"
                case "agy": "/opt/agy"
                case "codex": "/opt/codex"
                case "cursor-agent": "/opt/cursor-agent"
                case "opencode": "/opt/opencode"
                default: ""
                }
            },
            isExecutable: { !$0.isEmpty }
        )

        for runtime in AgentRuntimeAdapterRegistry.runtimeIDs {
            let report = await service.check(configuration: RuntimeReadinessConfiguration(
                runtime: runtime,
                claudePath: "",
                copilotPath: "",
                claudeProvider: .anthropic,
                vertexProjectID: "",
                vertexRegion: "",
                vertexOpusModel: "",
                vertexSonnetModel: "",
                vertexHaikuModel: ""
            ))

            #expect(report.checks.contains {
                $0.id == AgentRuntimeAdapterRegistry.adapter(for: runtime).readinessCheckID
            })
        }
    }

    @Test("Adapters own process command planning")
    @MainActor
    func adaptersOwnProcessCommandPlanning() {
        let workspace = Workspace(name: "Adapter", primaryPath: "/tmp/astra-adapter")
        let claudeTask = AgentTask(
            title: "Claude",
            goal: "Say hi",
            workspace: workspace,
            model: "claude-sonnet-4-6",
            runtime: .claudeCode
        )
        let copilotTask = AgentTask(
            title: "Copilot",
            goal: "Say hi",
            workspace: workspace,
            model: "gpt-5",
            runtime: .copilotCLI
        )
        let antigravityTask = AgentTask(
            title: "Antigravity",
            goal: "Say hi",
            workspace: workspace,
            model: "default",
            runtime: .antigravityCLI
        )
        let codexTask = AgentTask(
            title: "Codex",
            goal: "Say hi",
            workspace: workspace,
            model: "gpt-5.5",
            runtime: .codexCLI
        )
        let cursorTask = AgentTask(
            title: "Cursor",
            goal: "Say hi",
            workspace: workspace,
            model: "composer-2.5-fast",
            runtime: .cursorCLI
        )
        let openCodeTask = AgentTask(
            title: "OpenCode",
            goal: "Say hi",
            workspace: workspace,
            model: "opencode/big-pickle",
            runtime: .openCodeCLI
        )

        let claudePlan = AgentRuntimeAdapterRegistry
            .adapter(for: .claudeCode)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: claudeTask,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/claude",
                providerHomeDirectory: "",
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: nil,
                timeoutSeconds: 30
            ))
        let claudeResumePlan = AgentRuntimeAdapterRegistry
            .adapter(for: .claudeCode)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: claudeTask,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/claude",
                providerHomeDirectory: "",
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: nil,
                timeoutSeconds: 30,
                phase: "resume",
                nativeContinuationSessionID: "claude-session-1"
            ))
        let copilotPlan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: copilotTask,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/copilot-not-present",
                providerHomeDirectory: "/tmp/astra-provider-home",
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: nil,
                timeoutSeconds: 30
            ))
        let antigravityPlan = AgentRuntimeAdapterRegistry
            .adapter(for: .antigravityCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: antigravityTask,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/agy-not-present",
                providerHomeDirectory: "/tmp/astra-antigravity-home",
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: nil,
                timeoutSeconds: 30
            ))
        let codexPlan = AgentRuntimeAdapterRegistry
            .adapter(for: .codexCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: codexTask,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/codex-not-present",
                providerHomeDirectory: "/tmp/astra-codex-home",
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: nil,
                timeoutSeconds: 30
            ))
        let cursorPlan = AgentRuntimeAdapterRegistry
            .adapter(for: .cursorCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: cursorTask,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/cursor-agent-not-present",
                providerHomeDirectory: "",
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: nil,
                timeoutSeconds: 30
            ))
        let openCodePlan = AgentRuntimeAdapterRegistry
            .adapter(for: .openCodeCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: openCodeTask,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/opencode-not-present",
                providerHomeDirectory: "",
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: nil,
                timeoutSeconds: 30
            ))

        #expect(claudePlan.runtime == .claudeCode)
        #expect(claudePlan.executablePath == "/bin/claude")
        #expect(claudePlan.arguments.contains("--output-format"))
        #expect(claudePlan.arguments.contains("stream-json"))
        #expect(claudePlan.arguments.contains("--include-partial-messages"))
        #expect(claudePlan.arguments.contains("--resume") == false)
        #expect(claudePlan.commandPlannedFields["phase"] == "run")
        #expect(claudePlan.commandPlannedFields["supports_native_continuation"] == "true")
        #expect(claudePlan.commandPlannedFields["uses_native_continuation"] == "false")
        #expect(claudePlan.parsesJSONLines)
        #expect(claudePlan.providerVersion == nil)
        #expect(claudePlan.arguments.contains("--strict-mcp-config"))
        if let configIndex = claudePlan.arguments.firstIndex(of: "--mcp-config"),
           claudePlan.arguments.indices.contains(configIndex + 1) {
            let configDirectory = (claudePlan.arguments[configIndex + 1] as NSString).deletingLastPathComponent
            #expect(claudePlan.sandboxReadablePaths.contains(configDirectory))
        } else {
            Issue.record("Claude launch plan should include a governed MCP config file")
        }
        let keychainRoot = (FileManager.default.homeDirectoryForCurrentUser.path as NSString)
            .appendingPathComponent("Library/Keychains")
        #expect(claudePlan.sandboxReadablePaths.contains("\(keychainRoot)/login.keychain-db"))
        #expect(!claudePlan.sandboxReadablePaths.contains("\(keychainRoot)/metadata.keychain-db"))
        #expect(claudeResumePlan.arguments.starts(with: ["-p", "hello", "--resume", "claude-session-1"]))
        #expect(claudeResumePlan.commandPlannedFields["phase"] == "resume")
        #expect(claudeResumePlan.commandPlannedFields["uses_native_continuation"] == "true")
        #expect(claudeResumePlan.commandPlannedFields["native_session_prefix"] == "claude-s")

        #expect(copilotPlan.runtime == .copilotCLI)
        #expect(copilotPlan.executablePath == "/bin/copilot-not-present")
        #expect(copilotPlan.arguments.starts(with: ["--prompt", "hello", "--model"]))
        #expect(copilotPlan.directoriesToCreate.contains("/tmp/astra-provider-home"))
        #expect(copilotPlan.directoriesToCreate.contains("/tmp/astra-provider-home/logs"))
        #expect(copilotPlan.directoriesToCreate.contains(CopilotCLIRuntime.defaultHome()))
        #expect(copilotPlan.directoriesToCreate.contains(
            (FileManager.default.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent("Library/Caches/copilot")
        ))
        #expect(copilotPlan.sandboxReadablePaths.contains(CopilotCLIRuntime.defaultHome()))
        #expect(copilotPlan.sandboxReadablePaths.contains(
            (FileManager.default.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent(".config/gh")
        ))
        #expect(copilotPlan.sandboxReadablePaths.contains("\(keychainRoot)/login.keychain-db"))
        // metadata.keychain-db is intentionally NOT granted: it is unnecessary for
        // token retrieval and would leak the names of every stored credential.
        #expect(!copilotPlan.sandboxReadablePaths.contains("\(keychainRoot)/metadata.keychain-db"))
        // The shared-home injection-sensitive config files are carved out as read-only.
        #expect(copilotPlan.sandboxProtectedWriteDenyPaths.contains(
            (CopilotCLIRuntime.defaultHome() as NSString).appendingPathComponent("config.json")
        ))
        #expect(copilotPlan.sandboxProtectedWriteDenyPaths.contains(
            (CopilotCLIRuntime.defaultHome() as NSString).appendingPathComponent("mcp-config.json")
        ))
        #expect(copilotPlan.environment["COPILOT_HOME"] == CopilotCLIRuntime.defaultHome())
        #expect(copilotPlan.environment["HOME"] == FileManager.default.homeDirectoryForCurrentUser.path)
        #expect(copilotPlan.environment["XDG_CACHE_HOME"] == "/tmp/astra-provider-home/.cache")
        #expect(copilotPlan.environment["XDG_CONFIG_HOME"] == "/tmp/astra-provider-home/.config")
        #expect(copilotPlan.providerDetectedFields["runtime"] == AgentRuntimeID.copilotCLI.rawValue)
        #expect(["supports_private_env_filter", "uses_private_env_filter"].allSatisfy { LogSanitizer.sanitizeFields(copilotPlan.commandPlannedFields)[$0] != nil })
        #expect(antigravityPlan.runtime == .antigravityCLI)
        #expect(antigravityPlan.executablePath == "/bin/agy-not-present")
        // This binary was never probed for `--output-format`, and an
        // unprobed agy stays on plain text rather than risking a flag an
        // older build would reject. The context's 30 s idle timeout never
        // becomes agy's whole-turn limit.
        #expect(antigravityPlan.arguments.starts(with: ["--print", "hello", "--print-timeout", "0s"]))
        #expect(antigravityPlan.arguments.contains("--sandbox"))
        #expect(antigravityPlan.parsesJSONLines == false)
        #expect(antigravityPlan.environment["HOME"] == "/tmp/astra-antigravity-home")
        #expect(antigravityPlan.providerDetectedFields["runtime"] == AgentRuntimeID.antigravityCLI.rawValue)
        #expect(antigravityPlan.providerDetectedFields["provider_home_configured"] == "true")
        #expect(antigravityPlan.commandPlannedFields["model"] == AgentRuntimeAdapterRegistry.defaultModel(for: .antigravityCLI))
        #expect(antigravityPlan.commandPlannedFields["provider_model"] == AgentRuntimeAdapterRegistry.defaultModel(for: .antigravityCLI))
        #expect(antigravityPlan.arguments.contains("--model"))

        #expect(codexPlan.runtime == .codexCLI)
        #expect(codexPlan.executablePath == "/bin/codex-not-present")
        #expect(codexPlan.arguments.starts(with: ["exec", "--json", "--color", "never"]))
        #expect(codexPlan.arguments.contains("--model"))
        #expect(codexPlan.arguments.contains("gpt-5.5"))
        #expect(codexPlan.arguments.contains("--cd"))
        #expect(codexPlan.arguments.contains(workspace.primaryPath))
        #expect(codexPlan.arguments.contains("--sandbox"))
        #expect(codexPlan.arguments.contains("workspace-write"))
        #expect(codexPlan.arguments.contains(#"approval_policy="never""#))
        #expect(codexPlan.arguments.contains("--ask-for-approval") == false)
        #expect(codexPlan.arguments.last == "hello")
        #expect(codexPlan.parsesJSONLines)
        #expect(codexPlan.environment["CODEX_HOME"] == "/tmp/astra-codex-home")
        #expect(codexPlan.directoriesToCreate == ["/tmp/astra-codex-home"])
        #expect(codexPlan.sandboxReadablePaths.contains("/tmp/astra-codex-home"))
        #expect(codexPlan.sandboxReadablePaths.contains("/etc/codex"))
        #if os(macOS)
        #expect(codexPlan.sandboxReadablePaths.contains("/Library/Managed Preferences"))
        #endif
        #expect(codexPlan.providerDetectedFields["runtime"] == AgentRuntimeID.codexCLI.rawValue)
        #expect(codexPlan.providerDetectedFields["provider_home_configured"] == "true")
        #expect(codexPlan.commandPlannedFields["permission_policy"] == PermissionPolicy.restricted.rawValue)
        #expect(codexPlan.commandPlannedFields["sandbox_readable_path_count"] == String(codexPlan.sandboxReadablePaths.count))

        #expect(cursorPlan.runtime == .cursorCLI)
        #expect(cursorPlan.executablePath == "/bin/cursor-agent-not-present")
        #expect(cursorPlan.arguments.starts(with: ["--print", "--output-format", "stream-json"]))
        #expect(cursorPlan.arguments.contains("--stream-partial-output") == false)
        #expect(cursorPlan.arguments.contains("--trust"))
        #expect(cursorPlan.arguments.contains("--workspace"))
        #expect(cursorPlan.arguments.contains(workspace.primaryPath))
        #expect(cursorPlan.arguments.contains("--model"))
        #expect(cursorPlan.arguments.contains("composer-2.5-fast"))
        #expect(cursorPlan.arguments.contains("--sandbox"))
        #expect(cursorPlan.arguments.contains("enabled"))
        #expect(cursorPlan.arguments.last == "hello")
        #expect(cursorPlan.parsesJSONLines)
        #expect(cursorPlan.directoriesToCreate == [])
        #expect(cursorPlan.providerDetectedFields["runtime"] == AgentRuntimeID.cursorCLI.rawValue)
        #expect(cursorPlan.commandPlannedFields["permission_policy"] == PermissionPolicy.restricted.rawValue)

        #expect(openCodePlan.runtime == .openCodeCLI)
        #expect(openCodePlan.executablePath == "/bin/opencode-not-present")
        #expect(openCodePlan.arguments.starts(with: ["run", "--format", "json"]))
        #expect(openCodePlan.arguments.contains("--dir"))
        #expect(openCodePlan.arguments.contains(workspace.primaryPath))
        #expect(openCodePlan.arguments.contains("--model"))
        #expect(openCodePlan.arguments.contains("opencode/big-pickle"))
        #expect(openCodePlan.arguments.contains("--dangerously-skip-permissions") == false)
        #expect(openCodePlan.arguments.last == "hello")
        #expect(openCodePlan.parsesJSONLines)
        #expect(openCodePlan.directoriesToCreate == [])
        #expect(openCodePlan.providerDetectedFields["runtime"] == AgentRuntimeID.openCodeCLI.rawValue)
        #expect(openCodePlan.commandPlannedFields["permission_policy"] == PermissionPolicy.restricted.rawValue)
    }

    @Test("Claude Vertex launch plan grants ADC readable roots")
    @MainActor
    func claudeVertexLaunchPlanGrantsADCReadableRoots() {
        let defaults = UserDefaults.standard
        let keys = [
            AppStorageKeys.claudeProvider,
            AppStorageKeys.claudeVertexProjectID,
            AppStorageKeys.claudeVertexRegion,
            AppStorageKeys.claudeVertexOpusModel,
            AppStorageKeys.claudeVertexSonnetModel,
            AppStorageKeys.claudeVertexHaikuModel
        ]
        let previous = keys.map { key in (key, defaults.object(forKey: key)) }
        defer {
            for (key, value) in previous {
                if let value {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }

        defaults.set(ClaudeProvider.vertex.rawValue, forKey: AppStorageKeys.claudeProvider)
        defaults.set("test-project", forKey: AppStorageKeys.claudeVertexProjectID)
        defaults.set("us-east5", forKey: AppStorageKeys.claudeVertexRegion)
        defaults.removeObject(forKey: AppStorageKeys.claudeVertexOpusModel)
        defaults.removeObject(forKey: AppStorageKeys.claudeVertexSonnetModel)
        defaults.removeObject(forKey: AppStorageKeys.claudeVertexHaikuModel)

        let workspace = Workspace(name: "Adapter", primaryPath: "/tmp/astra-adapter")
        let task = AgentTask(
            title: "Claude",
            goal: "Say hi",
            workspace: workspace,
            model: "claude-sonnet-4-6",
            runtime: .claudeCode
        )
        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .claudeCode)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/claude",
                providerHomeDirectory: "",
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: nil,
                timeoutSeconds: 30
            ))
        let gcloudConfig = ExecutionEnvironmentCredentialProjection.defaultGCPADCHostPath()
        let adcFile = (gcloudConfig as NSString).appendingPathComponent(
            ExecutionEnvironmentCredentialProjection.gcpADCFileName
        )

        #expect(plan.environment["CLAUDE_CODE_USE_VERTEX"] == "1")
        #expect(plan.sandboxReadablePaths.contains(gcloudConfig))
        #expect(plan.sandboxReadablePaths.contains(adcFile))
        #expect(plan.commandPlannedFields["claude_vertex_adc_readable"] == "true")
    }

    @Test("Codex, Cursor, and OpenCode thread the Auto credential snapshot into env scoping")
    func selfSandboxingAdaptersThreadAutoCredentialSnapshotIntoEnvScoping() throws {
        // Without capabilityScope: context.capabilityResolutionSnapshot.providerLaunch,
        // these adapters recapture a fresh scope with approved-labels-only
        // access, dropping Auto mode's exposeAllConnectorCredentials decision.
        let runtimeDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Astra/Services/Runtime")
        let snippet = "capabilityScope: context.capabilityResolutionSnapshot.providerLaunch"
        for name in ["CodexCLIRuntimeAdapter.swift", "CursorCLIRuntimeAdapter.swift", "OpenCodeCLIRuntimeAdapter.swift"] {
            let source = try String(contentsOf: runtimeDirectory.appendingPathComponent(name), encoding: .utf8)
            #expect(source.contains(snippet), "\(name) should thread the Auto credential snapshot")
        }
    }

    @Test("Codex launch does not grant full disk read for SSH workspaces")
    @MainActor
    func codexLaunchDoesNotGrantFullDiskReadForSSHWorkspaces() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-codex-ssh-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let workspace = Workspace(name: "SSH", primaryPath: root.path)
        SSHConnectionManager.save([
            SSHConnection(
                name: "deid-jsn-workbench",
                host: "deid-as-service-jsn",
                user: "alvaro1_stanford_edu",
                keyPath: "~/.ssh/google_compute_engine",
                configAlias: "deid-jsn-workbench"
            )
        ], workspacePath: root.path)
        let task = AgentTask(
            title: "SSH task",
            goal: "Check the remote server",
            workspace: workspace,
            model: "gpt-5.5",
            runtime: .codexCLI
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .codexCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "ssh deid-jsn-workbench 'echo OK'",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/codex-not-present",
                providerHomeDirectory: "/tmp/astra-codex-home",
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: nil,
                timeoutSeconds: 30
            ))

        #expect(!plan.arguments.contains("sandbox_permissions=[\"disk-full-read-access\"]"))
        let helpers = try #require(TaskRuntimeHelperDirectory.path(for: task))
        #expect(plan.environment["PATH"]?.contains(helpers) == true)
    }

    @Test("Codex launch permission flags come from persisted provider render")
    @MainActor
    func codexLaunchPermissionFlagsComeFromPersistedProviderRender() throws {
        let workspace = Workspace(name: "Codex Render", primaryPath: "/tmp/astra-codex-render")
        let task = AgentTask(
            title: "Codex render",
            goal: "Check policy wiring",
            workspace: workspace,
            model: "gpt-5.5",
            runtime: .codexCLI
        )
        let manifestFlag = "--manifest-render-owned-permission-flag"
        let executionFlag = "--execution-render-should-not-win"
        let manifestRender = ProviderPolicyRender(
            providerID: .codexCLI,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: [],
            runtimeSupportTools: [],
            askFirstTools: [],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [manifestFlag],
            settingsSummary: "test",
            generatedConfigPreview: manifestFlag,
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        let executionRender = ProviderPolicyRender(
            providerID: .codexCLI,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: [],
            runtimeSupportTools: [],
            askFirstTools: [],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [executionFlag],
            settingsSummary: "test",
            generatedConfigPreview: executionFlag,
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        let manifest = RunPermissionManifest(
            taskID: task.id,
            runID: UUID(),
            phase: "test",
            providerID: .codexCLI,
            providerVersion: nil,
            model: "gpt-5.5",
            policyLevel: .review,
            policyScope: .builtInDefault,
            providerRender: manifestRender,
            workspacePath: workspace.primaryPath,
            additionalPaths: [],
            environmentKeyNames: [],
            credentialLabels: [],
            approvalsGranted: [],
            approvalGrants: []
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .codexCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/codex-not-present",
                providerHomeDirectory: "/tmp/astra-codex-home",
                permissionPolicy: .restricted,
                executionPolicy: .default.applyingProviderRender(executionRender),
                permissionManifest: manifest,
                timeoutSeconds: 30
            ))

        #expect(plan.arguments.contains(manifestFlag))
        #expect(!plan.arguments.contains(executionFlag))
    }

    @Test("Copilot launch permission flags follow manifest render when execution policy disagrees")
    @MainActor
    func copilotLaunchPermissionFlagsFollowManifestRenderWhenExecutionPolicyDisagrees() async throws {
        let workspaceURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-copilot-render-contract-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspaceURL) }
        try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
        let copilotPath = try await CopilotAdapterFixture.writeExecutable(in: workspaceURL)

        let workspace = Workspace(name: "Copilot Render", primaryPath: workspaceURL.path)
        let task = AgentTask(
            title: "Copilot render",
            goal: "explain who you are",
            workspace: workspace,
            model: "gpt-5.3-codex",
            runtime: .copilotCLI
        )
        let manifestPermissionArguments = ProviderPolicyRender.copilotLaunchPermissionArguments(
            policy: .restricted,
            allowedTools: ["read"],
            capabilities: CopilotCLICapabilities(helpText: CopilotAdapterFixture.helpText()),
            localToolCommands: [],
            runtimeSupportTools: Self.copilotRuntimeSupportToolPermissions(),
            allowAllPathsForSSHConnections: false
        )
        let manifest = Self.copilotManifest(
            task: task,
            workspacePath: workspace.primaryPath,
            allowedTools: ["read"],
            askFirstTools: [],
            cliArgumentsSummary: manifestPermissionArguments
        )
        let executionRender = ProviderPolicyRender(
            providerID: .copilotCLI,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: ["Write"],
            runtimeSupportTools: CopilotPolicyAdapter().runtimeSupportTools,
            askFirstTools: [],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [],
            settingsSummary: "test",
            generatedConfigPreview: "",
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: copilotPath,
                providerHomeDirectory: workspaceURL.appendingPathComponent("copilot-home", isDirectory: true).path,
                permissionPolicy: .restricted,
                executionPolicy: .default.applyingProviderRender(executionRender),
                permissionManifest: manifest,
                timeoutSeconds: 30
            ))

        let allowedEntries = Set(Self.argumentValues(after: "--allow-tool", in: plan.arguments))
        #expect(allowedEntries.contains("view"))
        #expect(allowedEntries.contains("grep"))
        #expect(allowedEntries.contains("glob"))
        #expect(!allowedEntries.contains("write"))
        #expect(manifest.providerRender.cliArgumentsSummary == manifestPermissionArguments)
        #expect(Self.copilotPermissionArguments(in: plan.arguments) == manifest.providerRender.cliArgumentsSummary)
        #expect(manifest.providerRender.generatedConfigPreview == manifestPermissionArguments.joined(separator: " "))
    }

    @Test("Claude live approvals withhold manifest ask-first tools when execution policy disagrees")
    @MainActor
    func claudeLiveApprovalsWithholdManifestAskFirstToolsWhenExecutionPolicyDisagrees() throws {
        let workspaceURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-claude-render-contract-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspaceURL) }
        try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)

        let workspace = Workspace(name: "Claude Render", primaryPath: workspaceURL.path)
        let task = AgentTask(
            title: "Claude render",
            goal: "explain who you are",
            workspace: workspace,
            model: "claude-sonnet-4-6",
            runtime: .claudeCode
        )
        let manifestRender = ProviderPolicyRender(
            providerID: .claudeCode,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: ["Read"],
            runtimeSupportTools: [],
            askFirstTools: ["Write"],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [],
            settingsSummary: "test",
            generatedConfigPreview: "",
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        let executionRender = ProviderPolicyRender(
            providerID: .claudeCode,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: ["Read", "Write"],
            runtimeSupportTools: [],
            askFirstTools: [],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [],
            settingsSummary: "test",
            generatedConfigPreview: "",
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        let manifest = RunPermissionManifest(
            taskID: task.id,
            runID: UUID(),
            phase: "test",
            providerID: .claudeCode,
            providerVersion: nil,
            model: "claude-sonnet-4-6",
            policyLevel: .review,
            policyScope: .builtInDefault,
            providerRender: manifestRender,
            workspacePath: workspace.primaryPath,
            additionalPaths: [],
            environmentKeyNames: [],
            credentialLabels: [],
            approvalsGranted: [],
            approvalGrants: []
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .claudeCode)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/claude",
                providerHomeDirectory: "",
                permissionPolicy: .restricted,
                executionPolicy: .default.applyingProviderRender(executionRender),
                permissionManifest: manifest,
                timeoutSeconds: 30,
                liveApprovalsEnabled: true
            ))

        let visibleToolsIndex = try #require(plan.arguments.firstIndex(of: "--tools"))
        #expect(plan.arguments[visibleToolsIndex + 1] == "Read,Write,mcp__astra_host__history")
        let allowedTools = Set(Self.argumentValues(after: "--allowedTools", in: plan.arguments))
        #expect(allowedTools == ["Read", "mcp__astra_host__history"])
    }

    // MARK: - Cross-provider manifest-render authority (all 6 providers)
    //
    // Codex ("Codex launch permission flags come from persisted provider render")
    // and Copilot ("Copilot launch permission flags follow manifest render when
    // execution policy disagrees") already prove this invariant for those two
    // providers, and Claude's dedicated test above proves it for the ask-first
    // tool set. The three tests below close the same coverage gap for
    // Antigravity, Cursor, and OpenCode: each provider's `xLaunchPermissionArguments()`
    // reads `cliArgumentsSummary` straight off the RunPermissionManifest's
    // persisted `providerRender` (see ProviderPolicyRenderLaunchArguments.swift),
    // so a conflicting execution-policy-derived render must NOT win at launch.

    @Test("Antigravity launch permission flags come from persisted provider render")
    @MainActor
    func antigravityLaunchPermissionFlagsComeFromPersistedProviderRender() throws {
        let workspace = Workspace(name: "Antigravity Render", primaryPath: "/tmp/astra-antigravity-render")
        let task = AgentTask(
            title: "Antigravity render",
            goal: "Check policy wiring",
            workspace: workspace,
            model: "antigravity-default",
            runtime: .antigravityCLI
        )
        let manifestFlag = "--manifest-render-owned-permission-flag"
        let executionFlag = "--execution-render-should-not-win"
        let manifestRender = ProviderPolicyRender(
            providerID: .antigravityCLI,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: [],
            runtimeSupportTools: [],
            askFirstTools: [],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [manifestFlag],
            settingsSummary: "test",
            generatedConfigPreview: manifestFlag,
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        let executionRender = ProviderPolicyRender(
            providerID: .antigravityCLI,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: [],
            runtimeSupportTools: [],
            askFirstTools: [],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [executionFlag],
            settingsSummary: "test",
            generatedConfigPreview: executionFlag,
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        let manifest = RunPermissionManifest(
            taskID: task.id,
            runID: UUID(),
            phase: "test",
            providerID: .antigravityCLI,
            providerVersion: nil,
            model: "antigravity-default",
            policyLevel: .review,
            policyScope: .builtInDefault,
            providerRender: manifestRender,
            workspacePath: workspace.primaryPath,
            additionalPaths: [],
            environmentKeyNames: [],
            credentialLabels: [],
            approvalsGranted: [],
            approvalGrants: []
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .antigravityCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/antigravity-not-present",
                providerHomeDirectory: "/tmp/astra-antigravity-home",
                permissionPolicy: .restricted,
                executionPolicy: .default.applyingProviderRender(executionRender),
                permissionManifest: manifest,
                timeoutSeconds: 30
            ))

        #expect(plan.arguments.contains(manifestFlag))
        #expect(!plan.arguments.contains(executionFlag))
    }

    @Test("Cursor launch permission flags come from persisted provider render")
    @MainActor
    func cursorLaunchPermissionFlagsComeFromPersistedProviderRender() throws {
        let workspace = Workspace(name: "Cursor Render", primaryPath: "/tmp/astra-cursor-render")
        let task = AgentTask(
            title: "Cursor render",
            goal: "Check policy wiring",
            workspace: workspace,
            model: "cursor-default",
            runtime: .cursorCLI
        )
        let manifestFlag = "--manifest-render-owned-permission-flag"
        let executionFlag = "--execution-render-should-not-win"
        let manifestRender = ProviderPolicyRender(
            providerID: .cursorCLI,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: [],
            runtimeSupportTools: [],
            askFirstTools: [],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [manifestFlag],
            settingsSummary: "test",
            generatedConfigPreview: manifestFlag,
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        let executionRender = ProviderPolicyRender(
            providerID: .cursorCLI,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: [],
            runtimeSupportTools: [],
            askFirstTools: [],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [executionFlag],
            settingsSummary: "test",
            generatedConfigPreview: executionFlag,
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        let manifest = RunPermissionManifest(
            taskID: task.id,
            runID: UUID(),
            phase: "test",
            providerID: .cursorCLI,
            providerVersion: nil,
            model: "cursor-default",
            policyLevel: .review,
            policyScope: .builtInDefault,
            providerRender: manifestRender,
            workspacePath: workspace.primaryPath,
            additionalPaths: [],
            environmentKeyNames: [],
            credentialLabels: [],
            approvalsGranted: [],
            approvalGrants: []
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .cursorCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/cursor-not-present",
                providerHomeDirectory: "/tmp/astra-cursor-home",
                permissionPolicy: .restricted,
                executionPolicy: .default.applyingProviderRender(executionRender),
                permissionManifest: manifest,
                timeoutSeconds: 30
            ))

        #expect(plan.arguments.contains(manifestFlag))
        #expect(!plan.arguments.contains(executionFlag))
    }

    @Test("OpenCode launch permission flags come from persisted provider render")
    @MainActor
    func openCodeLaunchPermissionFlagsComeFromPersistedProviderRender() throws {
        let workspace = Workspace(name: "OpenCode Render", primaryPath: "/tmp/astra-opencode-render")
        let task = AgentTask(
            title: "OpenCode render",
            goal: "Check policy wiring",
            workspace: workspace,
            model: "opencode-default",
            runtime: .openCodeCLI
        )
        let manifestFlag = "--manifest-render-owned-permission-flag"
        let executionFlag = "--execution-render-should-not-win"
        let manifestRender = ProviderPolicyRender(
            providerID: .openCodeCLI,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: [],
            runtimeSupportTools: [],
            askFirstTools: [],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [manifestFlag],
            settingsSummary: "test",
            generatedConfigPreview: manifestFlag,
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        let executionRender = ProviderPolicyRender(
            providerID: .openCodeCLI,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: [],
            runtimeSupportTools: [],
            askFirstTools: [],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [executionFlag],
            settingsSummary: "test",
            generatedConfigPreview: executionFlag,
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        let manifest = RunPermissionManifest(
            taskID: task.id,
            runID: UUID(),
            phase: "test",
            providerID: .openCodeCLI,
            providerVersion: nil,
            model: "opencode-default",
            policyLevel: .review,
            policyScope: .builtInDefault,
            providerRender: manifestRender,
            workspacePath: workspace.primaryPath,
            additionalPaths: [],
            environmentKeyNames: [],
            credentialLabels: [],
            approvalsGranted: [],
            approvalGrants: []
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .openCodeCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/opencode-not-present",
                providerHomeDirectory: "/tmp/astra-opencode-home",
                permissionPolicy: .restricted,
                executionPolicy: .default.applyingProviderRender(executionRender),
                permissionManifest: manifest,
                timeoutSeconds: 30
            ))

        #expect(plan.arguments.contains(manifestFlag))
        #expect(!plan.arguments.contains(executionFlag))
    }

    @Test("Copilot launch audit separates task and runtime support tools")
    @MainActor
    func copilotLaunchAuditSeparatesTaskAndRuntimeSupportTools() {
        let workspace = Workspace(name: "Copilot Support", primaryPath: "/tmp/astra-copilot-support")
        let task = AgentTask(
            title: "Copilot",
            goal: "Who are you?",
            workspace: workspace,
            model: "gpt-5",
            runtime: .copilotCLI
        )
        let supportTools = CopilotPolicyAdapter().runtimeSupportTools
        let permissionArguments = ProviderPolicyRender.copilotLaunchPermissionArguments(
            policy: .restricted,
            allowedTools: ["read"],
            capabilities: CopilotCLICapabilities(helpText: CopilotAdapterFixture.helpText()),
            localToolCommands: [],
            runtimeSupportTools: Self.copilotRuntimeSupportToolPermissions(),
            allowAllPathsForSSHConnections: false
        )
        let providerRender = ProviderPolicyRender(
            providerID: .copilotCLI,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: ["read"],
            runtimeSupportTools: supportTools,
            askFirstTools: [],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: permissionArguments,
            settingsSummary: "test",
            generatedConfigPreview: permissionArguments.joined(separator: " "),
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        let manifest = RunPermissionManifest(
            taskID: task.id,
            runID: UUID(),
            phase: "test",
            providerID: .copilotCLI,
            providerVersion: nil,
            model: "gpt-5",
            policyLevel: .review,
            policyScope: .builtInDefault,
            providerRender: providerRender,
            workspacePath: workspace.primaryPath,
            additionalPaths: [],
            environmentKeyNames: [],
            credentialLabels: [],
            approvalsGranted: [],
            approvalGrants: []
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/copilot-not-present",
                providerHomeDirectory: "/tmp/astra-provider-home",
                permissionPolicy: .restricted,
                executionPolicy: .approvedPlan(runtime: .copilotCLI, currentPermissionPolicy: .restricted, allowedTools: ["read"]),
                permissionManifest: manifest,
                timeoutSeconds: 30
            ))

        #expect(plan.commandPlannedFields["allowed_tools_count"] == "1")
        #expect(plan.commandPlannedFields["runtime_support_tool_count"] == "2")
        #expect(plan.commandPlannedFields["runtime_support_tool_names"] == "fetch_copilot_cli_documentation,report_intent")
        #expect(plan.arguments.contains("view"))
        #expect(plan.arguments.contains("grep"))
        #expect(plan.arguments.contains("glob"))
        #expect(plan.arguments.contains("fetch_copilot_cli_documentation"))
        #expect(plan.arguments.contains("report_intent"))
    }

    @Test("Artifact bootstrap policy adds minimal write only for artifact tasks")
    @MainActor
    func artifactBootstrapPolicyAddsMinimalWriteOnlyForArtifactTasks() {
        let workspace = Workspace(name: "Artifact Bootstrap", primaryPath: "/tmp/astra-artifact-bootstrap")
        let artifactTask = AgentTask(
            title: "Create Masterball puzzle web solver",
            goal: "createa web page wit a masterball (similar to rubicks cube but as aball ) with a solver in javascript",
            workspace: workspace,
            runtime: .copilotCLI
        )
        let informationalTask = AgentTask(
            title: "Explain",
            goal: "explain who you are",
            workspace: workspace,
            runtime: .copilotCLI
        )
        let namedDeliverableTask = AgentTask(
            title: "Report",
            goal: """
            Final deliverables:
            - ./results.txt
            """,
            workspace: workspace,
            runtime: .copilotCLI
        )

        #expect(ProviderArtifactBootstrapPolicy.launchTools(
            task: artifactTask, followsUpDeliveredRequest: false,
            permissionPolicy: .restricted,
            providerAllowedTools: ["Read", "Glob", "Grep"],
            askFirstTools: ["Write", "Edit", "Bash"]
        ) == ["Write"])
        #expect(ProviderArtifactBootstrapPolicy.launchTools(
            task: namedDeliverableTask, followsUpDeliveredRequest: false,
            permissionPolicy: .restricted,
            providerAllowedTools: ["Read", "Glob", "Grep"],
            askFirstTools: ["Write", "Edit", "Bash"]
        ) == ["Write"])
        #expect(ProviderArtifactBootstrapPolicy.launchTools(
            task: artifactTask, followsUpDeliveredRequest: false,
            permissionPolicy: .restricted,
            providerAllowedTools: ["Read", "Write"],
            askFirstTools: ["Write", "Edit", "Bash"]
        ).isEmpty)
        #expect(ProviderArtifactBootstrapPolicy.launchTools(
            task: artifactTask, followsUpDeliveredRequest: false,
            permissionPolicy: .autonomous,
            providerAllowedTools: ["Read"],
            askFirstTools: ["Write", "Edit", "Bash"]
        ).isEmpty)
        #expect(ProviderArtifactBootstrapPolicy.launchTools(
            task: informationalTask, followsUpDeliveredRequest: false,
            permissionPolicy: .restricted,
            providerAllowedTools: ["Read", "Glob", "Grep"],
            askFirstTools: ["Write", "Edit", "Bash"]
        ).isEmpty)
    }

    @Test("Copilot artifact launch grants bootstrap write without counting it as a task tool")
    @MainActor
    func copilotArtifactLaunchGrantsBootstrapWriteWithoutCountingAsTaskTool() async throws {
        let workspaceURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-copilot-artifact-bootstrap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspaceURL) }
        try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
        let copilotPath = try await CopilotAdapterFixture.writeExecutable(in: workspaceURL)

        let workspace = Workspace(name: "Copilot Artifact", primaryPath: workspaceURL.path)
        let task = AgentTask(
            title: "Create Masterball puzzle web solver",
            goal: "createa web page wit a masterball (similar to rubicks cube but as aball ) with a solver in javascript",
            workspace: workspace,
            model: "gpt-5.3-codex",
            runtime: .copilotCLI
        )
        task.reasoningEffort = "high"
        let manifest = Self.copilotManifest(
            task: task,
            workspacePath: workspace.primaryPath,
            allowedTools: ["read"],
            askFirstTools: ["Write", "Edit", "MultiEdit", "Bash"]
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: copilotPath,
                providerHomeDirectory: workspaceURL.appendingPathComponent("copilot-home", isDirectory: true).path,
                permissionPolicy: .restricted,
                executionPolicy: .approvedPlan(runtime: .copilotCLI, currentPermissionPolicy: .restricted, allowedTools: ["read"]),
                permissionManifest: manifest,
                timeoutSeconds: 30
            ))

        let allowedEntries = Set(Self.argumentValues(after: "--allow-tool", in: plan.arguments))
        let availableEntries = Set(Self.argumentValues(after: "--available-tools", in: plan.arguments))
        let effortIndex = try #require(plan.arguments.firstIndex(of: "--reasoning-effort"))

        #expect(plan.commandPlannedFields["allowed_tools_count"] == "1")
        #expect(plan.commandPlannedFields["provider_launch_allowed_tool_count"] == "3")
        #expect(plan.commandPlannedFields["artifact_bootstrap_profile"] == "true")
        #expect(plan.commandPlannedFields["artifact_bootstrap_tool_count"] == "1")
        #expect(plan.commandPlannedFields["artifact_bootstrap_tool_names"] == "Write")
        #expect(plan.commandPlannedFields["surfaced_ask_first_tool_count"] == "4")
        #expect(plan.commandPlannedFields["supports_reasoning_effort"] == "true")
        #expect(plan.commandPlannedFields["uses_reasoning_effort"] == "true")
        #expect(plan.arguments[plan.arguments.index(after: effortIndex)] == "high")
        #expect(allowedEntries.contains("view"))
        #expect(allowedEntries.contains("grep"))
        #expect(allowedEntries.contains("glob"))
        #expect(allowedEntries.contains("write"))
        #expect(!allowedEntries.contains("create"))
        #expect(!allowedEntries.contains("edit"))
        #expect(availableEntries.contains("create"))
        #expect(availableEntries.contains("edit"))
        #expect(availableEntries.contains("bash"))
        #expect(!availableEntries.contains("apply_patch"))
        #expect(!availableEntries.contains("rg"))
        #expect(!availableEntries.contains("shell"))
    }

    @Test("Copilot informational launch does not get artifact bootstrap write")
    @MainActor
    func copilotInformationalLaunchDoesNotGetArtifactBootstrapWrite() async throws {
        let workspaceURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-copilot-info-bootstrap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspaceURL) }
        try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
        let copilotPath = try await CopilotAdapterFixture.writeExecutable(in: workspaceURL)

        let workspace = Workspace(name: "Copilot Info", primaryPath: workspaceURL.path)
        let task = AgentTask(
            title: "Explain",
            goal: "explain who you are",
            workspace: workspace,
            model: "gpt-5.3-codex",
            runtime: .copilotCLI
        )
        let manifest = Self.copilotManifest(
            task: task,
            workspacePath: workspace.primaryPath,
            allowedTools: ["read"],
            askFirstTools: ["Write", "Edit", "MultiEdit", "Bash"]
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: copilotPath,
                providerHomeDirectory: workspaceURL.appendingPathComponent("copilot-home", isDirectory: true).path,
                permissionPolicy: .restricted,
                executionPolicy: .approvedPlan(runtime: .copilotCLI, currentPermissionPolicy: .restricted, allowedTools: ["read"]),
                permissionManifest: manifest,
                timeoutSeconds: 30
            ))

        let allowedEntries = Set(Self.argumentValues(after: "--allow-tool", in: plan.arguments))
        let availableEntries = Set(Self.argumentValues(after: "--available-tools", in: plan.arguments))

        #expect(plan.commandPlannedFields["allowed_tools_count"] == "1")
        #expect(plan.commandPlannedFields["provider_launch_allowed_tool_count"] == "2")
        #expect(plan.commandPlannedFields["artifact_bootstrap_profile"] == "false")
        #expect(plan.commandPlannedFields["artifact_bootstrap_tool_count"] == "0")
        #expect(plan.commandPlannedFields["surfaced_ask_first_tool_count"] == "4")
        #expect(plan.commandPlannedFields["uses_reasoning_effort"] == "false")
        #expect(!plan.arguments.contains("--reasoning-effort"))
        #expect(!allowedEntries.contains("write"))
        #expect(availableEntries.contains("create"))
        #expect(availableEntries.contains("edit"))
        #expect(availableEntries.contains("bash"))
        #expect(!availableEntries.contains("apply_patch"))
        #expect(!availableEntries.contains("rg"))
        #expect(!availableEntries.contains("shell"))
    }

    @Test("Copilot main launch honors the task's chosen reasoning effort outside artifact bootstrap")
    @MainActor
    func copilotLaunchHonorsTaskReasoningEffort() async throws {
        let workspaceURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-copilot-reasoning-effort-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspaceURL) }
        try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
        let copilotPath = try await CopilotAdapterFixture.writeExecutable(in: workspaceURL)

        let workspace = Workspace(name: "Copilot Effort", primaryPath: workspaceURL.path)
        let task = AgentTask(
            title: "Explain",
            goal: "explain who you are",
            workspace: workspace,
            model: "gpt-5.3-codex",
            runtime: .copilotCLI
        )
        task.reasoningEffort = "high"
        let manifest = Self.copilotManifest(
            task: task,
            workspacePath: workspace.primaryPath,
            allowedTools: ["read"],
            askFirstTools: ["Write", "Edit", "MultiEdit", "Bash"]
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: copilotPath,
                providerHomeDirectory: workspaceURL.appendingPathComponent("copilot-home", isDirectory: true).path,
                permissionPolicy: .restricted,
                executionPolicy: .approvedPlan(runtime: .copilotCLI, currentPermissionPolicy: .restricted, allowedTools: ["read"]),
                permissionManifest: manifest,
                timeoutSeconds: 30
            ))

        let effortIndex = try #require(plan.arguments.firstIndex(of: "--reasoning-effort"))
        #expect(plan.arguments[plan.arguments.index(after: effortIndex)] == "high")
        #expect(plan.commandPlannedFields["reasoning_effort"] == "high")
        #expect(plan.commandPlannedFields["uses_reasoning_effort"] == "true")
    }

    @Test("Claude launch surfaces ask-first tools without counting them as allowed task tools")
    @MainActor
    func claudeLaunchSurfacesAskFirstToolsWithoutCountingThemAsAllowedTaskTools() throws {
        let workspaceURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-claude-ask-first-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspaceURL) }
        try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)

        let workspace = Workspace(name: "Claude Ask First", primaryPath: workspaceURL.path)
        let task = AgentTask(
            title: "Claude",
            goal: "Create index.html",
            workspace: workspace,
            model: "claude-sonnet-4-6",
            runtime: .claudeCode
        )
        let providerRender = ProviderPolicyRender(
            providerID: .claudeCode,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: ["Read"],
            runtimeSupportTools: [],
            askFirstTools: ["Write", "Edit", "Bash"],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [],
            settingsSummary: "test",
            generatedConfigPreview: "",
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        let manifest = RunPermissionManifest(
            taskID: task.id,
            runID: UUID(),
            phase: "test",
            providerID: .claudeCode,
            providerVersion: nil,
            model: "claude-sonnet-4-6",
            policyLevel: .review,
            policyScope: .builtInDefault,
            providerRender: providerRender,
            workspacePath: workspace.primaryPath,
            additionalPaths: [],
            environmentKeyNames: [],
            credentialLabels: [],
            approvalsGranted: [],
            approvalGrants: []
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .claudeCode)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/claude",
                providerHomeDirectory: "",
                permissionPolicy: .restricted,
                executionPolicy: .approvedPlan(runtime: .claudeCode, currentPermissionPolicy: .restricted, allowedTools: ["Read"]),
                permissionManifest: manifest,
                timeoutSeconds: 30
            ))

        #expect(plan.commandPlannedFields["allowed_tools_count"] == "1")
        #expect(plan.commandPlannedFields["ask_first_tool_count"] == "3")
        #expect(plan.commandPlannedFields["ask_first_tool_names"] == "Bash,Edit,Write")
        #expect(plan.commandPlannedFields["uses_visible_tools_filter"] == "true")
        #expect(plan.commandPlannedFields["visible_tools_count"] == "5")
        #expect(plan.commandPlannedFields["visible_tool_names"] == "Bash,Edit,Read,Write,mcp__astra_host__history")
        #expect(plan.commandPlannedFields["artifact_bootstrap_profile"] == "true")
        #expect(plan.commandPlannedFields["artifact_bootstrap_tool_count"] == "1")
        #expect(plan.commandPlannedFields["artifact_bootstrap_tool_names"] == "Write")
        #expect(plan.commandPlannedFields["provider_launch_allowed_tool_count"] == "5")
        #expect(plan.commandPlannedFields["launch_effort"] == "low")
        let effortFlagIndex = try #require(plan.arguments.firstIndex(of: "--effort"))
        #expect(plan.arguments[effortFlagIndex + 1] == "low")
        let toolsFlagIndex = try #require(plan.arguments.firstIndex(of: "--tools"))
        #expect(plan.arguments[toolsFlagIndex + 1] == "Bash,Edit,Read,Write,mcp__astra_host__history")
        #expect(!plan.arguments[toolsFlagIndex + 1].contains("TaskCreate"))
        #expect(plan.arguments.contains("--allowedTools"))
        #expect(plan.arguments.contains("Read"))
        #expect(plan.arguments.contains("Write"))
        #expect(plan.arguments.contains("Edit"))
        #expect(plan.arguments.contains("Bash"))

        let settingsURL = workspaceURL
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("settings.local.json")
        let data = try Data(contentsOf: settingsURL)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let permissions = try #require(json["permissions"] as? [String: Any])
        let allow = try #require(permissions["allow"] as? [String])
        #expect(allow.contains("Read(*)"))
        #expect(allow.contains("Write(*)"))
        #expect(allow.contains("Edit(*)"))
        #expect(allow.contains("Bash(*)"))

        task.useAgentTeam = true
        let teamPlan = AgentRuntimeAdapterRegistry
            .adapter(for: .claudeCode)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/claude",
                providerHomeDirectory: "",
                permissionPolicy: .restricted,
                executionPolicy: .approvedPlan(runtime: .claudeCode, currentPermissionPolicy: .restricted, allowedTools: ["Read"]),
                permissionManifest: manifest,
                timeoutSeconds: 30
            ))
        let teamToolsFlagIndex = try #require(teamPlan.arguments.firstIndex(of: "--tools"))
        let teamTools = teamPlan.arguments[teamToolsFlagIndex + 1]
        #expect(teamTools.contains("TeamCreate"))
        #expect(teamTools.contains("TaskOutput"))
        #expect(teamPlan.commandPlannedFields["visible_tool_names"]?.contains("TeamCreate") == true)
    }

    @Test("Claude launch keeps informational tasks on default effort")
    @MainActor
    func claudeLaunchKeepsInformationalTasksOnDefaultEffort() throws {
        let workspaceURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-claude-default-effort-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspaceURL) }
        try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)

        let workspace = Workspace(name: "Claude Default Effort", primaryPath: workspaceURL.path)
        let task = AgentTask(
            title: "Explain",
            goal: "explain who you are",
            workspace: workspace,
            model: "claude-sonnet-4-6",
            runtime: .claudeCode
        )
        let providerRender = ProviderPolicyRender(
            providerID: .claudeCode,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: ["Read"],
            runtimeSupportTools: [],
            askFirstTools: ["Write", "Edit", "Bash"],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [],
            settingsSummary: "test",
            generatedConfigPreview: "",
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        let manifest = RunPermissionManifest(
            taskID: task.id,
            runID: UUID(),
            phase: "test",
            providerID: .claudeCode,
            providerVersion: nil,
            model: "claude-sonnet-4-6",
            policyLevel: .review,
            policyScope: .builtInDefault,
            providerRender: providerRender,
            workspacePath: workspace.primaryPath,
            additionalPaths: [],
            environmentKeyNames: [],
            credentialLabels: [],
            approvalsGranted: [],
            approvalGrants: []
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .claudeCode)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/claude",
                providerHomeDirectory: "",
                permissionPolicy: .restricted,
                executionPolicy: .approvedPlan(runtime: .claudeCode, currentPermissionPolicy: .restricted, allowedTools: ["Read"]),
                permissionManifest: manifest,
                timeoutSeconds: 30
            ))

        #expect(plan.commandPlannedFields["artifact_bootstrap_profile"] == "false")
        #expect(plan.commandPlannedFields["launch_effort"] == "default")
        #expect(!plan.arguments.contains("--effort"))
    }

    @Test("Claude main launch honors the task's chosen reasoning effort outside artifact bootstrap")
    @MainActor
    func claudeLaunchHonorsTaskReasoningEffort() throws {
        let workspaceURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-claude-reasoning-effort-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspaceURL) }
        try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)

        let workspace = Workspace(name: "Claude Effort", primaryPath: workspaceURL.path)
        let task = AgentTask(
            title: "Explain",
            goal: "explain who you are",
            workspace: workspace,
            model: "claude-sonnet-4-6",
            runtime: .claudeCode
        )
        task.reasoningEffort = "xhigh"
        let providerRender = ProviderPolicyRender(
            providerID: .claudeCode,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: ["Read"],
            runtimeSupportTools: [],
            askFirstTools: ["Write", "Edit", "Bash"],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [],
            settingsSummary: "test",
            generatedConfigPreview: "",
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        let manifest = RunPermissionManifest(
            taskID: task.id,
            runID: UUID(),
            phase: "test",
            providerID: .claudeCode,
            providerVersion: nil,
            model: "claude-sonnet-4-6",
            policyLevel: .review,
            policyScope: .builtInDefault,
            providerRender: providerRender,
            workspacePath: workspace.primaryPath,
            additionalPaths: [],
            environmentKeyNames: [],
            credentialLabels: [],
            approvalsGranted: [],
            approvalGrants: []
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .claudeCode)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/claude",
                providerHomeDirectory: "",
                permissionPolicy: .restricted,
                executionPolicy: .approvedPlan(runtime: .claudeCode, currentPermissionPolicy: .restricted, allowedTools: ["Read"]),
                permissionManifest: manifest,
                timeoutSeconds: 30
            ))

        #expect(plan.commandPlannedFields["artifact_bootstrap_profile"] == "false")
        #expect(plan.commandPlannedFields["launch_effort"] == "xhigh")
        let effortFlagIndex = try #require(plan.arguments.firstIndex(of: "--effort"))
        #expect(plan.arguments[effortFlagIndex + 1] == "xhigh")
    }

    @Test("Live approvals withhold ask-first tools from the Claude allow-list but keep them visible")
    @MainActor
    func liveApprovalsWithholdAskFirstToolsFromAllowListButKeepVisible() throws {
        let workspaceURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-claude-live-approvals-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspaceURL) }
        try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)

        let workspace = Workspace(name: "Claude Live Approvals", primaryPath: workspaceURL.path)
        let task = AgentTask(
            title: "Status",
            goal: "explain who you are",
            workspace: workspace,
            model: "claude-sonnet-4-6",
            runtime: .claudeCode
        )
        let providerRender = ProviderPolicyRender(
            providerID: .claudeCode,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: ["Read"],
            runtimeSupportTools: [],
            askFirstTools: ["Write", "Edit", "Bash"],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [],
            settingsSummary: "test",
            generatedConfigPreview: "",
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        let manifest = RunPermissionManifest(
            taskID: task.id,
            runID: UUID(),
            phase: "test",
            providerID: .claudeCode,
            providerVersion: nil,
            model: "claude-sonnet-4-6",
            policyLevel: .review,
            policyScope: .builtInDefault,
            providerRender: providerRender,
            workspacePath: workspace.primaryPath,
            additionalPaths: [],
            environmentKeyNames: [],
            credentialLabels: [],
            approvalsGranted: [],
            approvalGrants: []
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .claudeCode)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "hello",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/claude",
                providerHomeDirectory: "",
                permissionPolicy: .restricted,
                executionPolicy: .approvedPlan(runtime: .claudeCode, currentPermissionPolicy: .restricted, allowedTools: ["Read"]),
                permissionManifest: manifest,
                timeoutSeconds: 30,
                liveApprovalsEnabled: true
            ))

        // The provider is launched for live approvals…
        #expect(plan.arguments.contains("--permission-prompt-tool"))
        // …ask-first tools stay visible so the model can still invoke them…
        let toolsFlagIndex = try #require(plan.arguments.firstIndex(of: "--tools"))
        #expect(plan.arguments[toolsFlagIndex + 1] == "Bash,Edit,Read,Write,mcp__astra_host__history")
        // …but are NOT pre-allowed (separate --allowedTools args), so the
        // provider must ask before running them. Read stays allowed.
        #expect(plan.arguments.contains("--allowedTools"))
        #expect(plan.arguments.contains("Read"))
        #expect(!plan.arguments.contains("Bash"))
        #expect(!plan.arguments.contains("Edit"))
        #expect(!plan.arguments.contains("Write"))
        #expect(plan.commandPlannedFields["provider_launch_allowed_tool_count"] == "2")
        #expect(plan.commandPlannedFields["uses_live_approvals"] == "true")

        // The generated settings.local.json must not pre-allow ask-first tools
        // either — that was the floor hole that bypassed the live channel.
        let settingsURL = workspaceURL
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("settings.local.json")
        let data = try Data(contentsOf: settingsURL)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let permissions = try #require(json["permissions"] as? [String: Any])
        let allow = try #require(permissions["allow"] as? [String])
        #expect(allow.contains("Read(*)"))
        #expect(!allow.contains("Bash(*)"))
        #expect(!allow.contains("Write(*)"))
        #expect(!allow.contains("Edit(*)"))
    }

    @Test("Antigravity identifies its configuration without claiming it for a session-local model")
    @MainActor
    func antigravityDeclaresSharedLaunchStateAndSuggestionModelAvailability() throws {
        let adapter = AgentRuntimeAdapterRegistry.adapter(for: .antigravityCLI)
        let workspace = Workspace(name: "Provider State", primaryPath: "/tmp/astra-provider-state")
        let task = AgentTask(
            title: "Antigravity",
            goal: "Say hi",
            workspace: workspace,
            model: "Gemini 3.5 Flash",
            runtime: .antigravityCLI
        )
        let context = AgentRuntimeProcessLaunchContext(
            prompt: "hello",
            task: task,
            workspacePath: workspace.primaryPath,
            executablePath: "/bin/agy",
            providerHomeDirectory: "/tmp/astra-antigravity-home",
            permissionPolicy: .restricted,
            executionPolicy: .default,
            permissionManifest: nil,
            timeoutSeconds: 30
        )

        #expect(adapter.modelAvailabilityAuthority == .suggestions)
        #expect(!adapter.writesSharedLaunchState)
        #expect(try adapter.sharedLaunchStateKey(context: context)?.rawValue.contains("antigravity_cli:file-v1:") == true)
        #expect(try adapter.sharedLaunchStateKey(context: context)?.rawValue.contains("/tmp/astra-antigravity-home/.gemini/antigravity-cli/settings.json") == true)
        #expect(try AgentRuntimeAdapterRegistry.adapter(for: .claudeCode).sharedLaunchStateKey(context: context) == nil)
        #expect(try AgentRuntimeAdapterRegistry.adapter(for: .copilotCLI).sharedLaunchStateKey(context: context) == nil)
    }

    // Regression: a model edit made while queued on the shared-state gate must still land in the plan.
    @MainActor
    @Test("Antigravity launch plan reflects a model edit made after context construction")
    func antigravityLaunchPlanReflectsModelEditAfterContextConstruction() {
        let workspace = Workspace(name: "Gate Staleness", primaryPath: "/tmp/astra-antigravity-gate")
        let task = AgentTask(title: "Antigravity", goal: "Say hi", workspace: workspace, model: "Gemini 3.5 Flash", runtime: .antigravityCLI)
        let context = AgentRuntimeProcessLaunchContext(
            prompt: "hello", task: task, workspacePath: workspace.primaryPath, executablePath: "/bin/agy",
            providerHomeDirectory: "/tmp/astra-antigravity-home", permissionPolicy: .restricted,
            executionPolicy: .default, permissionManifest: nil, timeoutSeconds: 30)
        task.model = "Gemini 3.5 Pro" // edit while "queued" on the shared-state gate
        let plan = AgentRuntimeAdapterRegistry.adapter(for: .antigravityCLI).makeProcessLaunchPlan(context: context)
        #expect(plan.commandPlannedFields["model"] == "Gemini 3.5 Pro")
    }

    @Test("Claude Docker workspace mode routes native shell through ASTRA MCP helper")
    @MainActor
    func claudeDockerWorkspaceModeRoutesNativeShellThroughAstraMCPHelper() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-claude-docker-workspace-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let workspace = Workspace(name: "Docker Workspace", primaryPath: root.path)
        let task = AgentTask(
            title: "Summarize",
            goal: "Summarize files",
            workspace: workspace,
            model: "claude-sonnet-4-6",
            runtime: .claudeCode
        )
        let shellSkill = Skill(name: "Shell", allowedTools: ["Read", "Bash"])
        shellSkill.workspace = workspace
        task.skills = [shellSkill]
        let executionEnvironment = WorkspaceExecutionEnvironment(
            id: "image:workspace",
            kind: .dockerImage,
            displayName: "Workspace Image",
            image: "astra/workspace:latest",
            credentialProjections: [
                ExecutionEnvironmentCredentialProjection.gcpADC(
                    hostPath: root.appendingPathComponent(".config/gcloud").path
                )
            ]
        )
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(executionEnvironment)
        let runID = UUID(uuidString: "5EB2B3FA-CB19-4B0D-8BB2-D0673C49B113")

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .claudeCode)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "summarize",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/claude",
                providerHomeDirectory: "",
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: nil,
                timeoutSeconds: 30,
                runID: runID
            ))

        #expect(plan.executablePath == "/bin/claude")
        #expect(plan.environment["ASTRA_WORKSPACE_DOCKER_IMAGE"] == "astra/workspace:latest")
        #expect(plan.environment["ASTRA_WORKSPACE_DOCKER_CONTAINER"] == DockerWorkspaceMCPProjection.containerName(taskID: task.id))
        #expect(plan.environment["ASTRA_WORKSPACE_DOCKER_WORKDIR"] == "/workspace")
        #expect(plan.environment["ASTRA_WORKSPACE_DOCKER_ENV"]?.contains("GOOGLE_APPLICATION_CREDENTIALS") == true)
        let dockerConfigDirectory = try #require(plan.environment["DOCKER_CONFIG"])
        #expect(!dockerConfigDirectory.contains("/.astra/tasks/"))
        #expect(dockerConfigDirectory.hasPrefix(try #require(TaskDockerClientDirectory.path(for: task)) + "/"))
        #expect(!dockerConfigDirectory.contains("/.docker"))
        #expect(FileManager.default.fileExists(atPath: (dockerConfigDirectory as NSString).appendingPathComponent("config.json")))
        #expect(plan.commandPlannedFields["docker_workspace_executor"] == "true")
        #expect(plan.commandPlannedFields["docker_workspace_tool"] == DockerWorkspaceMCPProjection.providerToolPermission)
        #expect(plan.commandPlannedFields["docker_workspace_credential_projection_count"] == "1")
        #expect(plan.commandPlannedFields["native_shell_removed_for_workspace_executor"] == "true")
        #expect(plan.commandPlannedFields["host_control_plane_supported"] == "true")
        #expect(plan.environment["ASTRA_HOST_CONTROL_GCLOUD_EXECUTABLE"]?.isEmpty == false)
        #expect(plan.environment["ASTRA_HOST_CONTROL_DIAGNOSTICS_HOST"]?.contains("/.astra/tasks/") == true)

        let visibleToolsIndex = try #require(plan.arguments.firstIndex(of: "--tools"))
        let visibleTools = Set(plan.arguments[visibleToolsIndex + 1].split(separator: ",").map(String.init))
        #expect(visibleTools.contains(DockerWorkspaceMCPProjection.providerToolPermission))
        #expect(!visibleTools.contains("Bash"))

        let allowedTools = Self.argumentValues(after: "--allowedTools", in: plan.arguments)
        #expect(allowedTools.contains(DockerWorkspaceMCPProjection.providerToolPermission))
        #expect(allowedTools.contains(HostControlPlaneMCPProjection.providerToolPermission(for: "gcloud")))
        #expect(allowedTools.contains(HostControlPlaneMCPProjection.providerToolPermission(for: "ssh")))
        #expect(allowedTools.contains("Read"))
        #expect(!allowedTools.contains("Bash"))

        let deniedTools = Self.argumentValues(after: "--disallowedTools", in: plan.arguments)
        #expect(deniedTools.contains("Bash"))

        let mcpConfigIndex = try #require(plan.arguments.firstIndex(of: "--mcp-config"))
        let mcpConfigURL = URL(fileURLWithPath: plan.arguments[mcpConfigIndex + 1])
        let data = try Data(contentsOf: mcpConfigURL)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let servers = try #require(object["mcpServers"] as? [String: Any])
        let workspaceServer = try #require(servers[DockerWorkspaceMCPProjection.serverID] as? [String: Any])
        #expect(workspaceServer["command"] as? String == (RuntimePathResolver.astraToolsPath as NSString).appendingPathComponent("astra-workspace"))
        let env = try #require(workspaceServer["env"] as? [String: String])
        #expect(env["ASTRA_WORKSPACE_DOCKER_IMAGE"] == "${ASTRA_WORKSPACE_DOCKER_IMAGE}")
        #expect(env["ASTRA_WORKSPACE_DOCKER_ENV"] == "${ASTRA_WORKSPACE_DOCKER_ENV}")
        #expect(env["DOCKER_CONFIG"] == "${DOCKER_CONFIG}")
        let hostServer = try #require(servers[HostControlPlaneMCPProjection.serverID] as? [String: Any])
        #expect(hostServer["command"] as? String == (RuntimePathResolver.astraToolsPath as NSString).appendingPathComponent("astra-host-control"))
        let hostEnv = try #require(hostServer["env"] as? [String: String])
        #expect(hostEnv["ASTRA_HOST_CONTROL_GCLOUD_EXECUTABLE"] == "${ASTRA_HOST_CONTROL_GCLOUD_EXECUTABLE}")
        #expect(hostEnv["ASTRA_HOST_CONTROL_ALLOWED_TOOLS"] == "${ASTRA_HOST_CONTROL_ALLOWED_TOOLS}")
        #expect(hostEnv["ASTRA_HOST_CONTROL_CURRENT_DIRECTORY"] == "${ASTRA_HOST_CONTROL_CURRENT_DIRECTORY}")
        #expect(hostEnv["ASTRA_HOST_CONTROL_DIAGNOSTICS_HOST"] == "${ASTRA_HOST_CONTROL_DIAGNOSTICS_HOST}")
    }

    @Test("Copilot Docker workspace mode routes native shell through ASTRA MCP helper")
    @MainActor
    func copilotDockerWorkspaceModeRoutesNativeShellThroughAstraMCPHelper() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-copilot-docker-workspace-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let copilotPath = try await CopilotAdapterFixture.writeExecutable(in: root)

        let workspace = Workspace(name: "Docker Workspace", primaryPath: root.path)
        let task = AgentTask(
            title: "Summarize",
            goal: "Summarize files",
            workspace: workspace,
            model: "claude-sonnet-4.6",
            runtime: .copilotCLI
        )
        let shellSkill = Skill(name: "Shell", allowedTools: ["Read", "Bash"])
        shellSkill.workspace = workspace
        task.skills = [shellSkill]
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
            id: "image:workspace",
            kind: .dockerImage,
            displayName: "Workspace Image",
            image: "astra/workspace:latest",
            credentialProjections: [
                ExecutionEnvironmentCredentialProjection.gcpADC(
                    hostPath: root.appendingPathComponent(".config/gcloud").path
                )
            ]
        ))
        let runID = UUID(uuidString: "D7818CE9-3F7A-4E75-82DB-C0E8D2D2E916")

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "summarize",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: copilotPath,
                providerHomeDirectory: root.appendingPathComponent("copilot-home", isDirectory: true).path,
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: Self.copilotManifest(
                    task: task,
                    workspacePath: workspace.primaryPath,
                    allowedTools: ["Read"]
                        + DockerWorkspaceMCPProjection.toolNames.map {
                            DockerWorkspaceMCPProjection.providerToolPermission(for: $0)
                        }
                        + [HostControlPlaneMCPProjection.providerToolPermission(for: "gcloud")],
                    askFirstTools: []
                ),
                timeoutSeconds: 30,
                runID: runID
            ))

        #expect(plan.executablePath == copilotPath)
        #expect(plan.environment["ASTRA_WORKSPACE_DOCKER_IMAGE"] == "astra/workspace:latest")
        #expect(plan.environment["ASTRA_WORKSPACE_DOCKER_CONTAINER"] == DockerWorkspaceMCPProjection.containerName(taskID: task.id))
        #expect(plan.environment["ASTRA_WORKSPACE_DOCKER_ENV"]?.contains("GOOGLE_APPLICATION_CREDENTIALS") == true)
        let dockerConfigDirectory = try #require(plan.environment["DOCKER_CONFIG"])
        #expect(!dockerConfigDirectory.contains("/.astra/tasks/"))
        #expect(dockerConfigDirectory.hasPrefix(try #require(TaskDockerClientDirectory.path(for: task)) + "/"))
        #expect(!dockerConfigDirectory.contains("/.docker"))
        #expect(FileManager.default.fileExists(atPath: (dockerConfigDirectory as NSString).appendingPathComponent("config.json")))
        #expect(plan.commandPlannedFields["docker_workspace_executor"] == "true")
        #expect(plan.commandPlannedFields["docker_workspace_executor_supported"] == "true")
        #expect(plan.commandPlannedFields["docker_workspace_tool"] == DockerWorkspaceMCPProjection.providerToolPermission)
        #expect(plan.commandPlannedFields["docker_workspace_credential_projection_count"] == "1")
        #expect(plan.commandPlannedFields["host_control_plane_supported"] == "true")
        #expect(plan.environment["ASTRA_HOST_CONTROL_GCLOUD_EXECUTABLE"]?.isEmpty == false)
        #expect(plan.commandPlannedFields["uses_additional_mcp_config"] == "true")

        let configIndex = try #require(plan.arguments.firstIndex(of: "--additional-mcp-config"))
        #expect(plan.arguments.indices.contains(configIndex + 1))
        let configArg = plan.arguments[configIndex + 1]
        #expect(configArg.hasPrefix("@"))
        let mcpConfigURL = URL(fileURLWithPath: String(configArg.dropFirst()))
        let data = try Data(contentsOf: mcpConfigURL)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let servers = try #require(object["mcpServers"] as? [String: Any])
        let workspaceServer = try #require(servers[DockerWorkspaceMCPProjection.serverID] as? [String: Any])
        #expect(workspaceServer["command"] as? String == (RuntimePathResolver.astraToolsPath as NSString).appendingPathComponent("astra-workspace"))
        let env = try #require(workspaceServer["env"] as? [String: String])
        #expect(env["ASTRA_WORKSPACE_DOCKER_IMAGE"] == "${ASTRA_WORKSPACE_DOCKER_IMAGE}")
        #expect(env["ASTRA_WORKSPACE_DOCKER_ENV"] == "${ASTRA_WORKSPACE_DOCKER_ENV}")
        #expect(env["DOCKER_CONFIG"] == "${DOCKER_CONFIG}")
        let hostServer = try #require(servers[HostControlPlaneMCPProjection.serverID] as? [String: Any])
        #expect(hostServer["command"] as? String == (RuntimePathResolver.astraToolsPath as NSString).appendingPathComponent("astra-host-control"))
        let hostEnv = try #require(hostServer["env"] as? [String: String])
        #expect(hostEnv["ASTRA_HOST_CONTROL_GCLOUD_EXECUTABLE"] == "${ASTRA_HOST_CONTROL_GCLOUD_EXECUTABLE}")
        #expect(hostEnv["ASTRA_HOST_CONTROL_ALLOWED_TOOLS"] == "${ASTRA_HOST_CONTROL_ALLOWED_TOOLS}")
        #expect(hostEnv["ASTRA_HOST_CONTROL_CURRENT_DIRECTORY"] == "${ASTRA_HOST_CONTROL_CURRENT_DIRECTORY}")

        let allowTools = Self.argumentValues(after: "--allow-tool", in: plan.arguments)
        #expect(allowTools.contains("astra_workspace(workspace_shell)"))
        #expect(allowTools.contains("astra_host(gcloud)"))
        #expect(!allowTools.contains(DockerWorkspaceMCPProjection.providerToolPermission))
        #expect(!allowTools.contains { $0.contains("shell(") })
        let availableTools = Self.argumentValues(after: "--available-tools", in: plan.arguments)
        #expect(availableTools.contains("astra_workspace-workspace_shell"))
        #expect(availableTools.contains("astra_host-gcloud"))
        #expect(!availableTools.contains(DockerWorkspaceMCPProjection.providerToolPermission))
        #expect(!availableTools.contains("bash"))
    }

    @Test("Codex Docker workspace mode routes native shell through ASTRA MCP helper")
    @MainActor
    func codexDockerWorkspaceModeRoutesNativeShellThroughAstraMCPHelper() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-codex-docker-workspace-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let workspace = Workspace(name: "Docker Workspace", primaryPath: root.path)
        let task = AgentTask(
            title: "Summarize",
            goal: "Summarize files",
            workspace: workspace,
            model: "gpt-5.5",
            runtime: .codexCLI
        )
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
            id: "image:workspace",
            kind: .dockerImage,
            displayName: "Workspace Image",
            image: "astra/workspace:latest",
            credentialProjections: [
                ExecutionEnvironmentCredentialProjection.gcpADC(
                    hostPath: root.appendingPathComponent(".config/gcloud").path
                )
            ]
        ))
        let runID = UUID(uuidString: "F34F4B79-4906-4F26-BD27-F902D3EAC391")

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .codexCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "summarize",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/codex-not-present",
                providerHomeDirectory: root.appendingPathComponent("codex-home", isDirectory: true).path,
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: nil,
                timeoutSeconds: 30,
                runID: runID
            ))

        #expect(plan.executablePath == "/bin/codex-not-present")
        #expect(plan.environment["ASTRA_WORKSPACE_DOCKER_IMAGE"] == "astra/workspace:latest")
        #expect(plan.environment["ASTRA_WORKSPACE_DOCKER_CONTAINER"] == DockerWorkspaceMCPProjection.containerName(taskID: task.id))
        #expect(plan.environment["ASTRA_WORKSPACE_DOCKER_ENV"]?.contains("GOOGLE_APPLICATION_CREDENTIALS") == true)
        let dockerConfigDirectory = try #require(plan.environment["DOCKER_CONFIG"])
        #expect(!dockerConfigDirectory.contains("/.astra/tasks/"))
        #expect(dockerConfigDirectory.hasPrefix(try #require(TaskDockerClientDirectory.path(for: task)) + "/"))
        #expect(!dockerConfigDirectory.contains("/.docker"))
        #expect(FileManager.default.fileExists(atPath: (dockerConfigDirectory as NSString).appendingPathComponent("config.json")))
        #expect(plan.commandPlannedFields["docker_workspace_executor"] == "true")
        #expect(plan.commandPlannedFields["docker_workspace_executor_supported"] == "true")
        #expect(plan.commandPlannedFields["docker_workspace_tool"] == DockerWorkspaceMCPProjection.providerToolPermission)
        #expect(plan.commandPlannedFields["docker_workspace_credential_projection_count"] == "1")
        #expect(plan.commandPlannedFields["host_control_plane_supported"] == "true")
        #expect(plan.commandPlannedFields["uses_mcp_config_overrides"] == "true")
        #expect(plan.commandPlannedFields["mcp_server_ids"]?.contains(DockerWorkspaceMCPProjection.serverID) == true)
        #expect(plan.commandPlannedFields["mcp_server_ids"]?.contains(HostControlPlaneMCPProjection.serverID) == true)
        #expect(plan.environment["ASTRA_HOST_CONTROL_GCLOUD_EXECUTABLE"]?.isEmpty == false)

        let configValues = Self.argumentValues(after: "-c", in: plan.arguments)
        let mcpConfig = try #require(configValues.first { $0.hasPrefix("mcp_servers=") })
        #expect(mcpConfig.contains("\"astra_workspace\"={"))
        #expect(mcpConfig.contains("command=\"\((RuntimePathResolver.astraToolsPath as NSString).appendingPathComponent("astra-workspace"))\""))
        #expect(mcpConfig.contains("\"astra_host\"={"))
        #expect(mcpConfig.contains("command=\"\((RuntimePathResolver.astraToolsPath as NSString).appendingPathComponent("astra-host-control"))\""))
        #expect(mcpConfig.contains("args=[]"))
        for toolName in DockerWorkspaceMCPProjection.toolNames {
            #expect(mcpConfig.contains("\"\(toolName)\""))
        }
        for toolName in HostControlPlaneMCPProjection.toolNames {
            #expect(mcpConfig.contains("\"\(toolName)\""))
        }
        #expect(mcpConfig.contains("enabled_tools=["))
        #expect(mcpConfig.contains("default_tools_approval_mode=\"approve\""))
        let envVars = mcpConfig
        #expect(envVars.contains("ASTRA_WORKSPACE_DOCKER_IMAGE"))
        #expect(envVars.contains("ASTRA_WORKSPACE_DOCKER_ENV"))
        #expect(envVars.contains("ASTRA_WORKSPACE_TASK_ID"))
        #expect(envVars.contains("ASTRA_HOST_CONTROL_GCLOUD_EXECUTABLE"))
        #expect(envVars.contains("DOCKER_CONFIG"))
    }

    @Test("Docker workspace executor support follows the runtime's route into a container")
    func dockerWorkspaceExecutorSupportFollowsRuntimeRoute() {
        for descriptor in AgentRuntimeAdapterRegistry.descriptors {
            let profile = AgentRuntimeCapabilityProfile.defaultProfile(for: descriptor.id)
            #expect(
                DockerWorkspaceMCPProjection.supportsHostProviderWorkspaceExecutor(runtime: descriptor.id)
                    == profile.canDeliverDockerWorkspaceShell
            )
            #expect(
                HostControlPlaneMCPProjection.supportsHostControlPlane(runtime: descriptor.id)
                    == profile.canDeliverHostControlPlaneMCP
            )
        }
    }

    @Test("Copilot Docker workspace mode avoids broad native shell in Auto policy")
    @MainActor
    func copilotDockerWorkspaceModeAvoidsBroadNativeShellInAutoPolicy() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-copilot-docker-auto-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let copilotPath = root.appendingPathComponent("copilot")
        try """
        #!/bin/sh
        if [ "$1" = "help" ]; then
          cat <<'HELP'
        --allow-all --allow-all-tools --allow-all-paths --allow-all-urls --allow-tool TOOL --available-tools=TOOLS --excluded-tools=TOOLS --output-format=FORMAT --stream=MODE --no-ask-user --effort LEVEL --additional-mcp-config CONFIG
        HELP
          exit 0
        fi
        if [ "$1" = "--version" ] || [ "$1" = "version" ]; then
          echo "copilot fake 1.0"
          exit 0
        fi
        exit 0
        """.write(to: copilotPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: copilotPath.path)

        _ = try await CopilotCLIRuntime.requiredCapabilities(executablePath: copilotPath.path)

        let workspace = Workspace(name: "Docker Workspace", primaryPath: root.path)
        let task = AgentTask(
            title: "Inspect dbt",
            goal: "Check dbt in the configured Docker image",
            workspace: workspace,
            model: "claude-sonnet-4.6",
            runtime: .copilotCLI
        )
        let shellSkill = Skill(name: "Shell", allowedTools: ["Read", "Bash"])
        shellSkill.workspace = workspace
        task.skills = [shellSkill]
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
            id: "image:workspace",
            kind: .dockerImage,
            displayName: "Workspace Image",
            image: "astra/workspace:latest"
        ))

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "check dbt",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: copilotPath.path,
                providerHomeDirectory: root.appendingPathComponent("copilot-home", isDirectory: true).path,
                permissionPolicy: .autonomous,
                executionPolicy: .default,
                permissionManifest: Self.copilotManifest(
                    task: task,
                    workspacePath: workspace.primaryPath,
                    allowedTools: ["Read"]
                        + DockerWorkspaceMCPProjection.toolNames.map {
                            DockerWorkspaceMCPProjection.providerToolPermission(for: $0)
                        },
                    askFirstTools: []
                ),
                timeoutSeconds: 30,
                runID: UUID(uuidString: "7F2F42AD-F221-49A7-AC04-4434F0F03881")
            ))

        #expect(plan.commandPlannedFields["docker_workspace_executor"] == "true")
        #expect(plan.commandPlannedFields["permission_policy"] == PermissionPolicy.restricted.rawValue)
        #expect(!plan.arguments.contains("--allow-all"))
        #expect(!plan.arguments.contains("--allow-all-tools"))
        let allowTools = Self.argumentValues(after: "--allow-tool", in: plan.arguments)
        #expect(allowTools.contains("astra_workspace(workspace_shell)"))
        #expect(!allowTools.contains(DockerWorkspaceMCPProjection.providerToolPermission))
        #expect(!allowTools.contains { $0.contains("shell(") })
        let availableTools = Self.argumentValues(after: "--available-tools", in: plan.arguments)
        #expect(availableTools.contains("astra_workspace-workspace_shell"))
        #expect(!availableTools.contains(DockerWorkspaceMCPProjection.providerToolPermission))
        #expect(!availableTools.contains("bash"))
    }

    @Test("Copilot Docker Auto preflight manifest persists restricted launch flags")
    @MainActor
    func copilotDockerAutoPreflightManifestPersistsRestrictedLaunchFlags() async throws {
        let container = try makeAgentRuntimeAdapterContainer()
        let context = container.mainContext
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-copilot-docker-auto-preflight-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let copilotPath = try await CopilotAdapterFixture.writeExecutable(in: root)

        let workspace = Workspace(name: "Docker Auto Preflight", primaryPath: root.path)
        let task = AgentTask(
            title: "Inspect dbt",
            goal: "Check dbt in the configured Docker image",
            workspace: workspace,
            model: "gpt-5",
            runtime: .copilotCLI
        )
        let shellSkill = Skill(name: "Shell", allowedTools: ["Read", "Bash"])
        shellSkill.workspace = workspace
        task.skills = [shellSkill]
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
            id: "image:workspace",
            kind: .dockerImage,
            displayName: "Workspace Image",
            image: "astra/workspace:latest"
        ))
        let run = TaskRun(task: task)
        context.insert(workspace)
        context.insert(shellSkill)
        context.insert(task)
        context.insert(run)

        let manifest = AgentPolicyManifestService.recordPreflightManifest(
            task: task,
            run: run,
            runtime: .copilotCLI,
            model: "gpt-5",
            workspacePath: workspace.primaryPath,
            phase: "run",
            permissionPolicy: .autonomous,
            executionPolicy: .default,
            defaultPolicyLevelRaw: AgentPolicyLevel.autonomous.rawValue,
            providerCapabilities: AgentRuntimePolicyCapabilities(copilotCLI: CopilotCLICapabilities(helpText: """
            --allow-all --allow-all-tools --allow-all-paths --allow-all-urls --allow-tool TOOL --available-tools=TOOLS --excluded-tools=TOOLS --output-format=FORMAT --stream=MODE --no-ask-user --effort LEVEL --additional-mcp-config CONFIG
            """)),
            modelContext: context
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "check dbt",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: copilotPath,
                providerHomeDirectory: root.appendingPathComponent("copilot-home", isDirectory: true).path,
                permissionPolicy: .autonomous,
                executionPolicy: .default,
                permissionManifest: manifest,
                timeoutSeconds: 30,
                runID: UUID(uuidString: "C0D1A170-F1A6-4F51-95A7-AC04F0F03881")
            ))

        #expect(manifest.providerRender.permissionMode == .restricted)
        #expect(!manifest.providerRender.cliArgumentsSummary.contains("--allow-all"))
        #expect(!manifest.providerRender.cliArgumentsSummary.contains("--allow-all-tools"))
        #expect(!manifest.providerRender.allowedTools.contains("*"))
        #expect(AgentRuntimePolicyGuard(manifest: manifest).disposition(
            toolName: "bash",
            command: "echo outside-docker"
        ) == .denied)
        #expect(plan.commandPlannedFields["docker_workspace_executor"] == "true")
        #expect(plan.commandPlannedFields["permission_policy"] == PermissionPolicy.restricted.rawValue)
        #expect(!plan.arguments.contains("--allow-all"))
        #expect(!plan.arguments.contains("--allow-all-tools"))
        #expect(Self.copilotPermissionArguments(in: plan.arguments) == manifest.providerRender.cliArgumentsSummary)
    }

    @Test("Adapters own provider stream parsing")
    func adaptersOwnProviderStreamParsing() {
        let claude = AgentRuntimeAdapterRegistry.adapter(for: .claudeCode)
        let copilot = AgentRuntimeAdapterRegistry.adapter(for: .copilotCLI)
        let antigravity = AgentRuntimeAdapterRegistry.adapter(for: .antigravityCLI)
        let cursor = AgentRuntimeAdapterRegistry.adapter(for: .cursorCLI)
        let claudeLine = #"{"type":"assistant","message":{"content":[{"type":"text","text":"hello"}]}}"#
        let copilotLine = #"{"type":"agent.message.delta","data":{"text":"hello"}}"#
        let antigravityLine = "hello from antigravity"
        let cursorLine = #"{"type":"assistant","message":{"content":[{"type":"text","text":"hello"}]}}"#
        let permissionPrompt = "Allow access to these paths? (y/n):"

        #expect(claude.parseProcessEvents(line: claudeLine, parsesJSONLines: true).count == 1)
        // Claude now records through the same `AgentEvent` representation as
        // every other runtime, so its worker stream batch is `.agent`, not
        // `.parsed` (the callback path via `parseProcessEvents` above still
        // produces `ParsedEvent` unchanged).
        #expect(claude.parseWorkerStreamEvents(line: claudeLine, parsesJSONLines: true).agentEvents == [
            .text(text: "hello")
        ])
        #expect(copilot.parseProcessEvents(line: copilotLine, parsesJSONLines: true).isEmpty == false)
        #expect(copilot.parseWorkerStreamEvents(line: copilotLine, parsesJSONLines: true).agentEvents.isEmpty == false)
        #expect(antigravity.parseProcessEvents(line: antigravityLine, parsesJSONLines: false).isEmpty == false)
        #expect(antigravity.parseWorkerStreamEvents(line: antigravityLine, parsesJSONLines: false).agentEvents == [
            .text(text: "hello from antigravity\n")
        ])
        #expect(cursor.parseProcessEvents(line: cursorLine, parsesJSONLines: true).count == 1)
        #expect(cursor.parseWorkerStreamEvents(line: cursorLine, parsesJSONLines: true).agentEvents == [
            .assistantMessage(.cursorFrame(modelCallID: nil, text: "hello"))
        ])
        #expect(claude.blockingProcessPermissionMessage(line: permissionPrompt, parsesJSONLines: false) == nil)
        #expect(copilot.blockingProcessPermissionMessage(line: permissionPrompt, parsesJSONLines: false) != nil)
        #expect(antigravity.blockingProcessPermissionMessage(line: permissionPrompt, parsesJSONLines: false) != nil)
    }

    @Test("Copilot launch exposes browser bridge from follow-up context")
    @MainActor
    func copilotLaunchExposesBrowserBridgeFromFollowUpContext() throws {
        ShelfBrowserBridgeRegistry.shared.reset()
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-copilot-browser-context-\(UUID().uuidString)", isDirectory: true)
        defer {
            ShelfBrowserBridgeRegistry.shared.reset()
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let workspace = Workspace(name: "Browser Context", primaryPath: root.path)
        let task = AgentTask(
            title: "Continue task",
            goal: "Continue the task",
            workspace: workspace,
            model: "gpt-5",
            runtime: .copilotCLI
        )
        ShelfBrowserBridgeRegistry.shared.update(
            endpoint: "http://127.0.0.1:49152",
            currentURL: nil,
            currentTitle: nil,
            taskID: task.id,
            taskOwnerID: ShelfBrowserOwner(task).modelID,
            sessionID: task.id,
            isPresented: false,
            isEnabled: true
        )

        let hiddenEnvironment = AgentRuntimeProcessRunner.scopedEnvironmentVariables(for: task)
        #expect(hiddenEnvironment["ASTRA_BROWSER_URL"] == nil)

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "Use the browser shelf",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/copilot-not-present",
                providerHomeDirectory: root.appendingPathComponent("copilot-home").path,
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: nil,
                timeoutSeconds: 30,
                phase: "resume",
                contextText: "Use the browser shelf to inspect the current page."
            ))

        #expect(plan.environment["ASTRA_BROWSER_URL"] == "http://127.0.0.1:49152")
        #expect(plan.browserShimDirectory == TaskRuntimeHelperDirectory.path(for: task))
    }

    @Test("Copilot browser bridge launch plan records missing shell execution support")
    @MainActor
    func copilotBrowserBridgeLaunchPlanRecordsMissingShellExecutionSupport() throws {
        ShelfBrowserBridgeRegistry.shared.reset()
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-copilot-browser-shell-gap-\(UUID().uuidString)", isDirectory: true)
        defer {
            ShelfBrowserBridgeRegistry.shared.reset()
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let workspace = Workspace(name: "Browser Shell Gap", primaryPath: root.path)
        let task = AgentTask(
            title: "Use browser",
            goal: "Use the browser shelf",
            workspace: workspace,
            model: "gpt-5",
            runtime: .copilotCLI
        )
        ShelfBrowserBridgeRegistry.shared.update(
            endpoint: "http://127.0.0.1:49152",
            currentURL: nil,
            currentTitle: nil,
            taskID: task.id,
            taskOwnerID: ShelfBrowserOwner(task).modelID,
            sessionID: task.id,
            isPresented: false,
            isEnabled: true
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "Use the browser shelf",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: "/bin/copilot-not-present",
                providerHomeDirectory: root.appendingPathComponent("copilot-home").path,
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: Self.copilotManifest(
                    task: task,
                    workspacePath: workspace.primaryPath,
                    allowedTools: ["Read", BrowserBridgeMCPProjection.providerToolPermission],
                    askFirstTools: []
                ),
                timeoutSeconds: 30,
                phase: "run",
                contextText: "Use the browser shelf to inspect the current page."
            ))

        #expect(plan.environment["ASTRA_BROWSER_URL"] == "http://127.0.0.1:49152")
        #expect(plan.commandPlannedFields["browser_bridge_shell_tool_supported"] == "false")
        #expect(plan.commandPlannedFields["browser_bridge_launch_block_reason"] == "provider_missing_browser_control_tool")
    }

    @Test("Copilot browser bridge launch plan uses ASTRA browser MCP tool when supported")
    @MainActor
    func copilotBrowserBridgeLaunchPlanUsesAstraBrowserMCPToolWhenSupported() async throws {
        ShelfBrowserBridgeRegistry.shared.reset()
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-copilot-browser-mcp-\(UUID().uuidString)", isDirectory: true)
        defer {
            ShelfBrowserBridgeRegistry.shared.reset()
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let copilotPath = try await CopilotAdapterFixture.writeExecutable(in: root)

        let workspace = Workspace(name: "Browser MCP", primaryPath: root.path)
        let task = AgentTask(
            title: "Use browser",
            goal: "Use the browser shelf",
            workspace: workspace,
            model: "gpt-5",
            runtime: .copilotCLI
        )
        ShelfBrowserBridgeRegistry.shared.update(
            endpoint: "http://127.0.0.1:49152",
            currentURL: nil,
            currentTitle: nil,
            taskID: task.id,
            taskOwnerID: ShelfBrowserOwner(task).modelID,
            sessionID: task.id,
            accessToken: "browser-token",
            isPresented: false,
            isEnabled: true
        )

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "Use the browser shelf",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: copilotPath,
                providerHomeDirectory: root.appendingPathComponent("copilot-home").path,
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: Self.copilotManifest(
                    task: task,
                    workspacePath: workspace.primaryPath,
                    allowedTools: ["Read", BrowserBridgeMCPProjection.providerToolPermission],
                    askFirstTools: []
                ),
                timeoutSeconds: 30,
                phase: "run",
                contextText: "Use the browser shelf to inspect the current page."
            ))

        #expect(plan.environment["ASTRA_BROWSER_URL"] == "http://127.0.0.1:49152")
        #expect(plan.commandPlannedFields["browser_bridge_shell_tool_supported"] == "false")
        #expect(plan.commandPlannedFields["browser_bridge_mcp_tool_supported"] == "true")
        #expect(plan.commandPlannedFields["browser_bridge_tool_transport"] == "mcp")
        #expect(plan.commandPlannedFields["browser_bridge_launch_block_reason"] == "none")
        #expect(plan.commandPlannedFields["browser_bridge_mcp_tool"] == BrowserBridgeMCPProjection.providerToolPermission)

        let configIndex = try #require(plan.arguments.firstIndex(of: "--additional-mcp-config"))
        #expect(plan.arguments.indices.contains(configIndex + 1))
        let configArg = plan.arguments[configIndex + 1]
        #expect(configArg.hasPrefix("@"))
        let mcpConfigURL = URL(fileURLWithPath: String(configArg.dropFirst()))
        let data = try Data(contentsOf: mcpConfigURL)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let servers = try #require(object["mcpServers"] as? [String: Any])
        let browserServer = try #require(servers[BrowserBridgeMCPProjection.serverID] as? [String: Any])
        #expect(browserServer["command"] as? String == (RuntimePathResolver.astraToolsPath as NSString).appendingPathComponent("astra-browser"))
        #expect(browserServer["args"] as? [String] == ["mcp"])
        let env = try #require(browserServer["env"] as? [String: String])
        #expect(env["ASTRA_BROWSER_URL"] == "${ASTRA_BROWSER_URL}")
        #expect(env["ASTRA_BROWSER_TOKEN"] == "${ASTRA_BROWSER_TOKEN}")

        let allowTools = Self.argumentValues(after: "--allow-tool", in: plan.arguments)
        #expect(allowTools.contains("astra_browser(browser)"))
        #expect(!allowTools.contains(BrowserBridgeMCPProjection.providerToolPermission))
        let availableTools = Self.argumentValues(after: "--available-tools", in: plan.arguments)
        #expect(availableTools.contains("astra_browser-browser"))
        #expect(!availableTools.contains(BrowserBridgeMCPProjection.providerToolPermission))
    }

    @Test("Copilot GitHub host-control launch plan blocks when MCP config is unsupported")
    @MainActor
    func copilotGitHubHostControlLaunchPlanBlocksWhenMCPConfigIsUnsupported() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-copilot-github-no-mcp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let copilotPath = try await CopilotAdapterFixture.writeExecutable(in: root, supportsAdditionalMCPConfig: false)

        let workspace = Workspace(name: "GitHub Host Control", primaryPath: root.path)
        workspace.testEnabledCapabilityIDs = [HostControlPlaneMCPProjection.githubPackageID]
        let task = AgentTask(
            title: "Review PR",
            goal: "Use GitHub to inspect pull requests",
            workspace: workspace,
            model: "gpt-5",
            runtime: .copilotCLI
        )
        let githubSkill = Skill(
            name: "GitHub Workflow",
            allowedTools: ["Read"],
            behaviorInstructions: "Use ASTRA host-control GitHub MCP tool mcp__astra_host__github for GitHub operations."
        )
        githubSkill.originPackageID = HostControlPlaneMCPProjection.githubPackageID
        githubSkill.workspace = workspace
        task.skills = [githubSkill]

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "Review pull requests",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: copilotPath,
                providerHomeDirectory: root.appendingPathComponent("copilot-home").path,
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: nil,
                timeoutSeconds: 30,
                phase: "run",
                contextText: "Use GitHub to inspect pull requests."
            ))

        #expect(plan.commandPlannedFields["host_control_plane_supported"] == "false")
        #expect(plan.commandPlannedFields["host_control_plane_launch_block_reason"] == "host_control_plane_unsupported_runtime")
        #expect(plan.commandPlannedFields["host_control_plane_unsupported_detail"]?.contains("--additional-mcp-config") == true)
        #expect(plan.environment["ASTRA_HOST_CONTROL_ALLOWED_TOOLS"] == "github,history")
        #expect(plan.environment["ASTRA_HOST_CONTROL_CURRENT_DIRECTORY"] == workspace.primaryPath)
        // Anything a broker must not return inline goes to the task folder, not
        // the working directory: the working directory is usually a git
        // checkout, so an export dropped there is one `git add .` from a commit.
        let taskFolder = plan.environment["ASTRA_HOST_CONTROL_TASK_FOLDER"]
        #expect(taskFolder?.isEmpty == false)
        #expect(taskFolder != workspace.primaryPath)
        #expect(plan.arguments.contains("--additional-mcp-config") == false)
    }

    @Test("Copilot GitHub host-control launch strips native gh grants when MCP config is supported")
    @MainActor
    func copilotGitHubHostControlLaunchStripsNativeGHGrantsWhenMCPConfigIsSupported() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-copilot-github-host-control-no-native-gh-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let copilotPath = try await CopilotAdapterFixture.writeExecutable(in: root, supportsAdditionalMCPConfig: true)

        let workspace = Workspace(name: "GitHub Host Control", primaryPath: root.path)
        workspace.testEnabledCapabilityIDs = [HostControlPlaneMCPProjection.githubPackageID]
        let task = AgentTask(
            title: "Review PR",
            goal: "Use GitHub to inspect pull requests",
            workspace: workspace,
            model: "gpt-5",
            runtime: .copilotCLI
        )
        let legacyGitHubSkill = Skill(
            name: "GitHub Workflow",
            allowedTools: ["Read", "Bash"],
            behaviorInstructions: "Use ASTRA host-control GitHub MCP tool mcp__astra_host__github for GitHub operations."
        )
        legacyGitHubSkill.originPackageID = HostControlPlaneMCPProjection.githubPackageID
        legacyGitHubSkill.workspace = workspace
        task.skills = [legacyGitHubSkill]

        let legacyGHTool = LocalTool(
            name: "gh - GitHub CLI",
            toolDescription: "Inspect GitHub pull requests",
            toolType: "cli",
            command: "gh"
        )
        legacyGHTool.workspace = workspace

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "Review pull requests",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: copilotPath,
                providerHomeDirectory: root.appendingPathComponent("copilot-home").path,
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: nil,
                timeoutSeconds: 30,
                phase: "run",
                contextText: "Use GitHub to inspect pull requests."
            ))

        #expect(plan.commandPlannedFields["host_control_plane_supported"] == "true")
        #expect(plan.environment["ASTRA_HOST_CONTROL_ALLOWED_TOOLS"] == "github,history")
        #expect(plan.arguments.contains("--additional-mcp-config"))
        let joinedArguments = plan.arguments.joined(separator: " ")
        #expect(joinedArguments.contains("astra_host-github"))
        #expect(!joinedArguments.contains("shell(gh:*)"))
    }

    @Test("Host-control launch diagnostics name the required host tools")
    @MainActor
    func hostControlLaunchDiagnosticsNameRequiredHostTools() async throws {
        let sharedMetadata = HostControlPlaneRuntimeLaunchGuard.planMetadata(
            runtime: .openCodeCLI,
            requiredTools: ["gcloud", "bq"]
        )
        #expect(sharedMetadata["host_control_plane_tool_count"] == "2")
        #expect(sharedMetadata["host_control_plane_supported"] == "true")
        #expect(sharedMetadata["host_control_plane_unsupported_detail"] == "")

        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-copilot-docker-host-control-detail-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let copilotPath = try await CopilotAdapterFixture.writeExecutable(in: root, supportsAdditionalMCPConfig: false)

        let workspace = Workspace(name: "Docker Workspace", primaryPath: root.path)
        let task = AgentTask(
            title: "Inspect cloud",
            goal: "Inspect cloud resources from Docker",
            workspace: workspace,
            model: "claude-sonnet-4.6",
            runtime: .copilotCLI
        )
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
            id: "image:workspace",
            kind: .dockerImage,
            displayName: "Workspace Image",
            image: "astra/workspace:latest"
        ))

        let plan = AgentRuntimeAdapterRegistry
            .adapter(for: .copilotCLI)
            .makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
                prompt: "inspect cloud",
                task: task,
                workspacePath: workspace.primaryPath,
                executablePath: copilotPath,
                providerHomeDirectory: root.appendingPathComponent("copilot-home", isDirectory: true).path,
                permissionPolicy: .restricted,
                executionPolicy: .default,
                permissionManifest: nil,
                timeoutSeconds: 30,
                runID: UUID(uuidString: "94E22B8A-5084-47F0-9D3A-C05F5829500B")
            ))

        let detail = try #require(plan.commandPlannedFields["host_control_plane_unsupported_detail"])
        #expect(detail.contains("github, gcloud, bq, ssh, jira"))
        #expect(!detail.contains("host-control GitHub MCP server"))
    }

    @Test("CDP-only browser tasks inject required controlled engine into browser environment")
    @MainActor
    func cdpOnlyBrowserTasksInjectRequiredControlledEngineIntoBrowserEnvironment() throws {
        ShelfBrowserBridgeRegistry.shared.reset()
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-controlled-browser-required-\(UUID().uuidString)", isDirectory: true)
        defer {
            ShelfBrowserBridgeRegistry.shared.reset()
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let workspace = Workspace(name: "Controlled Browser Requirement", primaryPath: root.path)
        let task = AgentTask(
            title: "Use controlled browser",
            goal: "Use the ASTRA Controlled Browser / CDP browser automation engine. Do not use the embedded WebKit browser path.",
            workspace: workspace,
            model: "claude-sonnet-4-6",
            runtime: .claudeCode
        )
        ShelfBrowserBridgeRegistry.shared.update(
            endpoint: "http://127.0.0.1:49152",
            currentURL: "https://example.com",
            currentTitle: "Example",
            taskID: task.id,
            taskOwnerID: ShelfBrowserOwner(task).modelID,
            sessionID: task.id,
            isPresented: true,
            isEnabled: true
        )

        let env = AgentRuntimeProcessRunner.scopedEnvironmentVariables(for: task)

        #expect(env["ASTRA_BROWSER_URL"] == "http://127.0.0.1:49152")
        #expect(env["ASTRA_BROWSER_REQUIRED_ENGINE"] == "controlled-cdp")
    }

    @Test("Generic browser tasks do not inject a required engine")
    @MainActor
    func genericBrowserTasksDoNotInjectRequiredEngine() throws {
        ShelfBrowserBridgeRegistry.shared.reset()
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-generic-browser-required-\(UUID().uuidString)", isDirectory: true)
        defer {
            ShelfBrowserBridgeRegistry.shared.reset()
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let workspace = Workspace(name: "Generic Browser", primaryPath: root.path)
        let task = AgentTask(
            title: "Use browser",
            goal: "Use the browser shelf to inspect the current page.",
            workspace: workspace,
            model: "claude-sonnet-4-6",
            runtime: .claudeCode
        )
        ShelfBrowserBridgeRegistry.shared.update(
            endpoint: "http://127.0.0.1:49152",
            currentURL: "https://example.com",
            currentTitle: "Example",
            taskID: task.id,
            taskOwnerID: ShelfBrowserOwner(task).modelID,
            sessionID: task.id,
            isPresented: true,
            isEnabled: true
        )

        let env = AgentRuntimeProcessRunner.scopedEnvironmentVariables(for: task)

        #expect(env["ASTRA_BROWSER_URL"] == "http://127.0.0.1:49152")
        #expect(env["ASTRA_BROWSER_REQUIRED_ENGINE"] == nil)
    }

    private static func copilotManifest(
        task: AgentTask,
        workspacePath: String,
        allowedTools: [String],
        askFirstTools: [String],
        cliArgumentsSummary: [String] = []
    ) -> RunPermissionManifest {
        let manifestAllowedTools = Array(Set(
            allowedTools + ProviderArtifactBootstrapPolicy.launchTools(
                task: task, followsUpDeliveredRequest: false,
                permissionPolicy: .restricted,
                providerAllowedTools: allowedTools,
                askFirstTools: askFirstTools
            )
        )).sorted()
        let manifestPermissionArguments = cliArgumentsSummary.isEmpty
            ? ProviderPolicyRender.copilotLaunchPermissionArguments(
                policy: .restricted,
                allowedTools: manifestAllowedTools,
                capabilities: CopilotCLICapabilities(helpText: CopilotAdapterFixture.helpText()),
                localToolCommands: [],
                runtimeSupportTools: Self.copilotRuntimeSupportToolPermissions(),
                allowAllPathsForSSHConnections: false
            )
            : cliArgumentsSummary
        let providerRender = ProviderPolicyRender(
            providerID: .copilotCLI,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: manifestAllowedTools,
            runtimeSupportTools: CopilotPolicyAdapter().runtimeSupportTools,
            askFirstTools: askFirstTools,
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: manifestPermissionArguments,
            settingsSummary: "test",
            generatedConfigPreview: manifestPermissionArguments.joined(separator: " "),
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )
        return RunPermissionManifest(
            taskID: task.id,
            runID: UUID(),
            phase: "test",
            providerID: .copilotCLI,
            providerVersion: nil,
            model: task.model,
            policyLevel: .review,
            policyScope: .builtInDefault,
            providerRender: providerRender,
            workspacePath: workspacePath,
            additionalPaths: [],
            environmentKeyNames: [],
            credentialLabels: [],
            approvalsGranted: [],
            approvalGrants: []
        )
    }

    private static func argumentValues(after flag: String, in arguments: [String]) -> [String] {
        guard let index = arguments.firstIndex(of: flag) else { return [] }
        let start = arguments.index(after: index)
        guard start < arguments.endIndex else { return [] }
        return Array(arguments[start...].prefix { !$0.hasPrefix("--") })
    }

    private static func copilotPermissionArguments(in arguments: [String]) -> [String] {
        guard let flagIndex = arguments.firstIndex(of: "--allow-tool") else { return [] }
        let endIndex = arguments[flagIndex...].firstIndex(of: "--available-tools") ?? arguments.endIndex
        return Array(arguments[flagIndex..<endIndex])
    }

    private static func copilotRuntimeSupportToolPermissions() -> [String] {
        CopilotPolicyAdapter().runtimeSupportTools.compactMap { descriptor in
            let permission = descriptor.providerNativePermission?.trimmingCharacters(in: .whitespacesAndNewlines)
            return permission?.isEmpty == false ? permission : nil
        }.sorted()
    }
}
