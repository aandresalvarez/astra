import Testing
import Foundation
import SwiftData
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
import ASTRACore

private func makeRuntimeComponentContainer() throws -> ModelContainer {
    let schema = ASTRASchema.current
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    return try ModelContainer(for: schema, migrationPlan: ASTRAMigrationPlan.self, configurations: [config])
}

private actor RuntimeComponentCompletionRecorder {
    private var completed: Set<Int> = []

    func record(_ value: Int) {
        completed.insert(value)
    }

    func snapshot() -> Set<Int> {
        completed
    }
}

private actor RecordingDockerImageReadinessChecker: DockerImageReadinessChecking {
    private let result: DockerImageReadiness
    private var images: [String] = []

    init(result: DockerImageReadiness) {
        self.result = result
    }

    func checkedImages() -> [String] {
        images
    }

    func checkImageReadiness(_ image: String) async -> DockerImageReadiness {
        images.append(image)
        return result
    }
}

@Suite("Agent Runtime Async Work")
@MainActor
struct AgentRuntimeAsyncWorkTests {
    @Test("Ordered main actor queue preserves enqueue order")
    func orderedMainActorQueuePreservesOrder() async {
        let queue = OrderedMainActorTaskQueue()
        var values: [Int] = []

        queue.add { values.append(1) }
        queue.add { values.append(2) }
        queue.add { values.append(3) }

        await queue.drainAll()

        #expect(values == [1, 2, 3])
        #expect(queue.count == 3)
    }

    @Test("Pending task collector drains all submitted tasks")
    func pendingTaskCollectorDrainsTasks() async {
        let collector = PendingTaskCollector()
        let recorder = RuntimeComponentCompletionRecorder()

        for index in 0..<4 {
            collector.add(Task {
                await recorder.record(index)
            })
        }

        await collector.drainAll()

        #expect(await recorder.snapshot() == Set(0..<4))
        #expect(collector.count == 4)
    }

    @Test("Ordered queue joins a suspended ownership write before later events")
    func orderedQueueJoinsSuspendedWrite() async {
        let queue = OrderedMainActorTaskQueue()
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        var values: [Int] = []
        queue.add {
            values.append(1)
            entered.continuation.yield(())
            for await _ in release.stream { break }
            values.append(2)
        }
        queue.add { values.append(3) }
        for await _ in entered.stream { break }
        #expect(values == [1])
        release.continuation.yield(())
        await queue.drainAll()
        entered.continuation.finish(); release.continuation.finish()
        #expect(values == [1, 2, 3])
    }
}

@Suite("Agent Runtime Progress Timeout Policy")
@MainActor
struct AgentRuntimeProgressTimeoutPolicyTests {
    @Test("Run phases are typed but preserve manifest string encoding")
    func runPhasesAreTypedButPreserveManifestStringEncoding() throws {
        let manifest = RunPermissionManifest(
            taskID: UUID(),
            runID: UUID(),
            phase: .approvedPlan,
            providerID: .claudeCode,
            providerVersion: nil,
            model: "test-model",
            policyLevel: .build,
            policyScope: .globalDefault,
            providerRender: ProviderPolicyRender.failClosedLaunchRender(for: .claudeCode),
            workspacePath: "/tmp/runtime-phase",
            additionalPaths: [],
            environmentKeyNames: [],
            credentialLabels: [],
            approvalsGranted: []
        )

        let data = try JSONEncoder().encode(manifest)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains(#""phase":"approved_plan""#))

        let decoded = try JSONDecoder().decode(RunPermissionManifest.self, from: data)
        #expect(decoded.phase == .approvedPlan)
        #expect(RunPhase(rawValue: "resume") == .resume)
        #expect(RunPhase(rawValue: "custom_phase").rawValue == "custom_phase")
    }

    @Test("Runtime launch protocols use typed run phase")
    func runtimeLaunchProtocolsUseTypedRunPhase() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let adapterSource = try String(
            contentsOf: repoRoot
                .appendingPathComponent("Astra")
                .appendingPathComponent("Services")
                .appendingPathComponent("Runtime")
                .appendingPathComponent("AgentRuntimeAdapter.swift"),
            encoding: .utf8
        )
        let runnerSource = try String(
            contentsOf: repoRoot
                .appendingPathComponent("Astra")
                .appendingPathComponent("Services")
                .appendingPathComponent("Runtime")
                .appendingPathComponent("AgentRuntimeProcessRunner.swift"),
            encoding: .utf8
        )

        #expect(adapterSource.contains("func shouldPrepareIsolation(phase: RunPhase) -> Bool"))
        #expect(adapterSource.contains("let phase: RunPhase"))
        #expect(runnerSource.contains("phase: RunPhase = .run"))
        #expect(!adapterSource.contains("func shouldPrepareIsolation(phase: String) -> Bool"))
    }

    @Test("Provider messages centralize runtime copy")
    func providerMessagesCentralizeRuntimeCopy() {
        #expect(ProviderMessages.start(providerName: nil, goal: "Say hi") == "Agent started working on: Say hi")
        #expect(ProviderMessages.start(providerName: "Codex", goal: "Say hi") == "Codex started working on: Say hi")
        #expect(ProviderMessages.manualCompletion(providerName: nil, phase: .resume) == "Follow-up completed.")
        #expect(ProviderMessages.manualCompletion(providerName: "Codex", phase: .run) == "Codex finished.")
        #expect(ProviderMessages.failurePrefix(providerName: nil, phase: .resume, exitCode: 2) == "Follow-up failed (exit 2).")
        #expect(ProviderMessages.failurePrefix(providerName: "Codex", phase: .run, exitCode: 2) == "Codex exited with code 2.")
        #expect(ProviderMessages.timeout(phase: .resume, timeoutSeconds: 12) == "Resume idle timeout - no output for 12s. Process killed.")
        #expect(ProviderMessages.maxTurns(phase: .resume, maxTurns: 3) == "Max turns reached (3) during resume. Process killed.")
        #expect(ProviderMessages.missingExecutable(
            providerName: "Codex",
            installAction: "Install Codex CLI",
            authAction: "authenticate with `codex login`."
        ) == "Codex CLI not found. Install Codex CLI, then authenticate with `codex login`.")
    }

    @Test("Agent runtime worker depends on process runner protocol")
    func agentRuntimeWorkerDependsOnProcessRunnerProtocol() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let workerSource = try String(
            contentsOf: repoRoot
                .appendingPathComponent("Astra")
                .appendingPathComponent("Services")
                .appendingPathComponent("Runtime")
                .appendingPathComponent("AgentRuntimeWorker.swift"),
            encoding: .utf8
        )
        let runnerSource = try String(
            contentsOf: repoRoot
                .appendingPathComponent("Astra")
                .appendingPathComponent("Services")
                .appendingPathComponent("Runtime")
                .appendingPathComponent("AgentRuntimeProcessRunner.swift"),
            encoding: .utf8
        )

        #expect(runnerSource.contains("protocol AgentRuntimeProcessRunning"))
        #expect(workerSource.contains("private let processRunner: any AgentRuntimeProcessRunning"))
        #expect(workerSource.contains("processRunner: any AgentRuntimeProcessRunning = AgentRuntimeProcessRunner()"))
        #expect(!workerSource.contains("private let processRunner: AgentRuntimeProcessRunner"))
    }

    @Test("Artifact tasks receive a wider bounded semantic progress window")
    func artifactTasksReceiveWiderBoundedSemanticProgressWindow() {
        let workspace = Workspace(name: "Progress Timeout", primaryPath: "/tmp/progress-timeout")
        let artifactTask = AgentTask(
            title: "Create Masterball page",
            goal: "createa web page wit a masterball with a solver in javascript",
            workspace: workspace
        )
        let informationalTask = AgentTask(
            title: "Explain",
            goal: "explain the Masterball puzzle",
            workspace: workspace
        )
        let namedDeliverableTask = AgentTask(
            title: "Report",
            goal: """
            Final deliverables:
            - ./results.txt
            """,
            workspace: workspace
        )

        #expect(AgentRuntimeProgressTimeoutPolicy.semanticProgressTimeout(
            task: artifactTask,
            phase: "run",
            idleTimeoutSeconds: 180
        ) == 360)
        #expect(AgentRuntimeProgressTimeoutPolicy.semanticProgressTimeout(
            task: artifactTask,
            phase: "run",
            idleTimeoutSeconds: 240
        ) == 360)
        #expect(AgentRuntimeProgressTimeoutPolicy.semanticProgressTimeout(
            task: artifactTask,
            phase: "run",
            idleTimeoutSeconds: 30
        ) == 60)
        // A resume is where the deliverable usually gets written, so it needs
        // the wide window at least as much as the first run does.
        #expect(AgentRuntimeProgressTimeoutPolicy.semanticProgressTimeout(
            task: artifactTask,
            phase: "resume",
            idleTimeoutSeconds: 240
        ) == 360)
        #expect(AgentRuntimeProgressTimeoutPolicy.semanticProgressTimeout(
            task: artifactTask,
            phase: "approved_plan",
            idleTimeoutSeconds: 240
        ) == 360)
        #expect(AgentRuntimeProgressTimeoutPolicy.semanticProgressTimeout(
            task: informationalTask,
            phase: "run",
            idleTimeoutSeconds: 240
        ) == 180)
        #expect(AgentRuntimeProgressTimeoutPolicy.semanticProgressTimeout(
            task: informationalTask,
            phase: "resume",
            idleTimeoutSeconds: 240
        ) == 180)
        #expect(!TaskDeliverableExpectation.requiresStandaloneArtifact(namedDeliverableTask))
        #expect(AgentRuntimeProgressTimeoutPolicy.semanticProgressTimeout(
            task: namedDeliverableTask,
            phase: "run",
            idleTimeoutSeconds: 240
        ) == 360)
    }

    /// The property that makes this policy depend on the watchdog rather than
    /// merely inform it: for a deliverable task, every idle timeout below 360s
    /// produces a window *wider* than the idle deadline itself. The generic
    /// idle branch therefore has to stand down while that window is live, or
    /// the number this function returns is never reached and the widening is
    /// dead code — which is what it was. See
    /// `artifactWindowDefersTheGenericIdleDeadline`.
    @Test("A deliverable window is always wider than a sub-360s idle deadline")
    func deliverableWindowOutlivesShortIdleDeadlines() throws {
        let workspace = Workspace(name: "Deliverable Window", primaryPath: "/tmp/deliverable-window")
        let artifactTask = AgentTask(
            title: "Report",
            goal: """
            Final deliverables:
            - ./results.txt
            """,
            workspace: workspace
        )

        for idleTimeout in [30.0, 60.0, 120.0, 180.0, 300.0, 359.0] {
            let window = AgentRuntimeProgressTimeoutPolicy.semanticProgressTimeout(
                task: artifactTask,
                phase: "resume",
                idleTimeoutSeconds: idleTimeout
            )
            #expect(window > idleTimeout, "an idle timeout of \(idleTimeout)s must widen")
        }

        // At and past the 360s cap the two orders swap back, and the semantic
        // branch reaches its deadline first on its own. Nothing to defer.
        #expect(AgentRuntimeProgressTimeoutPolicy.semanticProgressTimeout(
            task: artifactTask,
            phase: "resume",
            idleTimeoutSeconds: 600
        ) < 600)
    }
}

@Suite("Agent Runtime Launch Preflight")
@MainActor
struct AgentRuntimeLaunchPreflightTests {
    @Test("Launch admission normalizes a persisted runtime removed from the registry")
    func launchAdmissionNormalizesRemovedPersistedRuntime() throws {
        let legacyRuntime = try #require(AgentRuntimeID(rawValue: "local_mlx"))
        let task = AgentTask(
            title: "Legacy local model task",
            goal: "Continue with an available provider",
            runtime: legacyRuntime
        )
        task.runtimeExplicitlySelected = true
        let configuration = AgentRuntimeConfiguration(defaultRuntimeID: .codexCLI)
        let selectedRuntime = configuration.selectedRuntime(for: task)

        let changed = AgentRuntimeLaunchRuntimeResolver.reconcilePersistedRuntime(
            task: task,
            selectedRuntime: selectedRuntime,
            phase: "resume"
        )

        #expect(selectedRuntime == .codexCLI)
        #expect(changed)
        #expect(task.runtimeID == AgentRuntimeID.codexCLI.rawValue)
        #expect(!task.runtimeExplicitlySelected)
    }

    @Test("Launch admission preserves a registered explicit runtime selection")
    func launchAdmissionPreservesRegisteredExplicitRuntimeSelection() {
        let task = AgentTask(
            title: "Explicit provider task",
            goal: "Keep using the selected provider",
            runtime: .codexCLI
        )
        task.runtimeExplicitlySelected = true

        let changed = AgentRuntimeLaunchRuntimeResolver.reconcilePersistedRuntime(
            task: task,
            selectedRuntime: .codexCLI,
            phase: "resume"
        )

        #expect(!changed)
        #expect(task.runtimeID == AgentRuntimeID.codexCLI.rawValue)
        #expect(task.runtimeExplicitlySelected)
    }

    @Test("Capability preflight uses the canonical run runtime over stale task metadata")
    func capabilityPreflightUsesCanonicalRunRuntime() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let legacyRuntime = try #require(AgentRuntimeID(rawValue: "local_mlx"))
        let workspace = Workspace(name: "Legacy runtime", primaryPath: NSTemporaryDirectory())
        let task = AgentTask(
            title: "Continue legacy task",
            goal: "Use the admitted runtime",
            workspace: workspace,
            runtime: legacyRuntime
        )
        task.status = .running
        let run = TaskRun(task: task)
        run.runtimeID = AgentRuntimeID.codexCLI.rawValue
        context.insert(workspace)
        context.insert(task)
        context.insert(run)
        var observedRuntimes: [AgentRuntimeID] = []

        let result = AgentRuntimeLaunchPreflight.preflightCapabilitiesBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: context,
            phase: "resume",
            runtimeProfile: { runtime in
                observedRuntimes.append(runtime)
                return AgentRuntimeCapabilityProfileService.profile(for: runtime, executablePath: "")
            }
        )

        #expect(result.didPass)
        #expect(observedRuntimes == [.codexCLI])
        #expect(task.status == .running)
        #expect(run.status == .running)
    }

    @Test("Prepare task folder creates canonical output directories")
    func prepareTaskFolderCreatesDirectories() throws {
        let root = NSTemporaryDirectory() + "runtime-preflight-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)

        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Preflight", primaryPath: root)
        let task = AgentTask(title: "Task", goal: "Goal", workspace: workspace)
        context.insert(workspace)
        context.insert(task)

        let result = AgentRuntimeLaunchPreflight.prepareTaskFolderForLaunchResult(
            task,
            modelContext: context,
            phase: "run"
        )

        #expect(result.status == .taskFolderPrepared)
        #expect(result.didPass)
        #expect(result.auditFields["result"] == "taskFolderPrepared")
        #expect(FileManager.default.fileExists(atPath: TaskWorkspaceAccess(task: task).taskFolder))
        #expect(FileManager.default.fileExists(atPath: (TaskWorkspaceAccess(task: task).taskFolder as NSString).appendingPathComponent("outputs")))
        #expect(task.status == .draft)
        #expect(task.unreadAt == nil)
    }

    @Test("Artifact preflight prepares task-output parents from structured, validation, and legacy paths")
    func artifactPreflightPreparesTaskOutputParents() throws {
        let root = NSTemporaryDirectory() + "runtime-artifact-preflight-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)

        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Preflight", primaryPath: root)
        let task = AgentTask(title: "Task", goal: "Goal", workspace: workspace)
        context.insert(workspace)
        context.insert(task)

        let plan = TaskPlanPayload(
            title: "Nested artifacts",
            goal: "Write files",
            steps: [
                TaskPlanPayloadStep(
                    id: "requirements",
                    title: "Gather requirements",
                    detail: "Create content/content.md and assets/ placeholders.",
                    likelyTools: ["Write"],
                    doneSignal: "docs/requirements.md created",
                    outputs: [
                        TaskPlanStepOutput(kind: .file, scope: .taskOutput, path: "docs/requirements.md")
                    ]
                )
            ],
            validationContract: TaskValidationContract(assertions: [
                TaskValidationAssertion(
                    id: "homepage",
                    description: "Homepage exists",
                    method: .artifact,
                    path: "public/index.html"
                ),
                TaskValidationAssertion(
                    id: "about-text",
                    description: "About page names Med13",
                    method: .textContains,
                    path: "pages/about/index.html",
                    evidenceQuery: "Med13"
                )
            ])
        )

        let prepared = TaskExecutionArtifactPreparer.prepareTaskOutputArtifacts(
            task: task,
            plan: plan,
            step: plan.steps.first,
            modelContext: context,
            phase: "approved_plan"
        )

        let taskFolder = TaskWorkspaceAccess(task: task).taskFolder
        #expect(prepared)
        #expect(FileManager.default.fileExists(atPath: (taskFolder as NSString).appendingPathComponent("docs")))
        #expect(FileManager.default.fileExists(atPath: (taskFolder as NSString).appendingPathComponent("content")))
        #expect(FileManager.default.fileExists(atPath: (taskFolder as NSString).appendingPathComponent("assets")))
        #expect(FileManager.default.fileExists(atPath: (taskFolder as NSString).appendingPathComponent("public")))
        #expect(FileManager.default.fileExists(atPath: (taskFolder as NSString).appendingPathComponent("pages/about")))
        #expect(!FileManager.default.fileExists(atPath: (taskFolder as NSString).appendingPathComponent("docs/requirements.md")))
        #expect(task.events.contains { $0.type == "astra.artifact_preflight" && $0.payload.contains("preparedDirectories") })
    }

    @Test("Artifact preflight rejects unsafe task-output paths without creating outside directories")
    func artifactPreflightRejectsUnsafeTaskOutputPaths() throws {
        let root = NSTemporaryDirectory() + "runtime-artifact-preflight-reject-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)

        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Preflight", primaryPath: root)
        let task = AgentTask(title: "Task", goal: "Goal", workspace: workspace)
        context.insert(workspace)
        context.insert(task)

        let plan = TaskPlanPayload(
            title: "Unsafe artifacts",
            goal: "Write files",
            steps: [
                TaskPlanPayloadStep(
                    id: "unsafe",
                    title: "Unsafe",
                    outputs: [
                        TaskPlanStepOutput(kind: .file, scope: .taskOutput, path: "../escape/result.md"),
                        TaskPlanStepOutput(kind: .file, scope: .workspace, path: "docs/workspace.md")
                    ]
                )
            ]
        )

        let prepared = TaskExecutionArtifactPreparer.prepareTaskOutputArtifacts(
            task: task,
            plan: plan,
            step: plan.steps.first,
            modelContext: context,
            phase: "approved_plan"
        )

        let taskFolder = TaskWorkspaceAccess(task: task).taskFolder
        #expect(prepared)
        #expect(!FileManager.default.fileExists(atPath: (root as NSString).appendingPathComponent("escape")))
        #expect(!FileManager.default.fileExists(atPath: (root as NSString).appendingPathComponent("docs")))
        #expect(!FileManager.default.fileExists(atPath: (taskFolder as NSString).appendingPathComponent("docs")))
        let event = try #require(task.events.first { $0.type == "astra.artifact_preflight" })
        switch event.decodePayload(
            as: TaskArtifactPreflightEventPayload.self,
            expecting: TaskEventTypes.System.astraArtifactPreflight
        ) {
        case .success(let payload):
            #expect(payload.rejectedPaths.contains("../escape/result.md"))
            #expect(payload.skippedPaths.contains("docs/workspace.md"))
        case .failure(let error):
            Issue.record("Expected typed artifact preflight payload, got \(error)")
        }
    }

    @Test("Prepare task folder failure marks task failed before provider launch")
    func prepareTaskFolderFailureMarksTaskFailed() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Invalid", primaryPath: "/dev/null")
        let task = AgentTask(title: "Task", goal: "Goal", workspace: workspace)
        context.insert(workspace)
        context.insert(task)

        let result = AgentRuntimeLaunchPreflight.prepareTaskFolderForLaunchResult(
            task,
            modelContext: context,
            phase: "run"
        )

        #expect(result.status == .taskFolderCreateFailed)
        #expect(!result.didPass)
        #expect(result.reason == "task_folder_create_failed")
        #expect(result.auditFields["result"] == "taskFolderCreateFailed")
        #expect(task.status == .failed)
        #expect(task.completedAt != nil)
        #expect(task.unreadAt != nil)
        #expect(task.events.contains { $0.type == "error" && $0.payload.contains("could not create") })
    }

    @Test("Pre-launch failure marks run and task failed with stop reason")
    func finishPreLaunchFailurePersistsFailure() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Task", goal: "Goal")
        let run = TaskRun(task: task)
        context.insert(task)
        context.insert(run)

        AgentRuntimeLaunchPreflight.finishPreLaunchFailure(
            task: task,
            run: run,
            modelContext: context,
            reason: "connector_preflight_failed",
            payload: "Connector failed"
        )

        #expect(task.status == .failed)
        #expect(run.status == .failed)
        #expect(run.stopReason == "connector_preflight_failed")
        #expect(run.completedAt != nil)
        #expect(task.unreadAt != nil)
        #expect(task.events.contains { $0.type == "error" && $0.run?.id == run.id && $0.payload == "Connector failed" })
    }

    @Test("Runtime readiness preflight surfaces provider authentication remediation")
    func runtimeReadinessPreflightSurfacesAuthRemediation() async throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Provider Auth", primaryPath: NSTemporaryDirectory())
        let task = AgentTask(
            title: "Who are you",
            goal: "who are you?",
            workspace: workspace,
            runtime: .openCodeCLI
        )
        task.status = .running
        let run = TaskRun(task: task)
        context.insert(workspace)
        context.insert(task)
        context.insert(run)
        let blockedReport = RuntimeReadinessReport(checks: [
            RuntimeReadinessCheck(
                id: "opencode-account",
                title: "OpenCode account",
                detail: "No OpenCode credentials are configured.",
                state: .blocked,
                remediation: "Run `opencode auth login`, then retry."
            )
        ])

        let result = AgentRuntimeLaunchPreflight.preflightRuntimeReadinessBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            report: blockedReport
        )

        #expect(!result.didPass)
        #expect(result.status == .runtimeReadinessFailed)
        #expect(result.reason == "runtime_readiness_failed")
        #expect(task.status == .failed)
        #expect(run.status == .failed)
        #expect(run.stopReason == "runtime_readiness_failed")
        #expect(task.events.contains {
            $0.type == "error" &&
                $0.run?.id == run.id &&
                $0.payload.contains("OpenCode account check failed before the agent ran") &&
                $0.payload.contains("No OpenCode credentials are configured.") &&
                $0.payload.contains("opencode auth login")
        })
    }

    @Test("Capability preflight blocks selected package skill without required connector")
    func capabilityPreflightBlocksSelectedPackageSkillWithoutConnector() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Legacy Jira", primaryPath: NSTemporaryDirectory())
        let jiraSkill = Skill(name: "Jira Agent", allowedTools: ["Read", "Bash"])
        jiraSkill.workspace = workspace
        let task = AgentTask(title: "Use Jira", goal: "List Jira tickets", workspace: workspace)
        task.skills = [jiraSkill]
        task.status = .running
        let run = TaskRun(task: task)
        context.insert(workspace)
        context.insert(jiraSkill)
        context.insert(task)
        context.insert(run)

        let result = AgentRuntimeLaunchPreflight.preflightCapabilitiesBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: context,
            phase: "run"
        )

        #expect(result.status == .capabilityRuntimeResourcesMissing)
        #expect(!result.didPass)
        #expect(result.reason == "capability_runtime_resources_missing")
        #expect(result.auditFields["diagnostic_result"] == "capabilityRuntimeResourcesMissing")
        #expect(result.auditFields["app_bundle_path"]?.isEmpty == false)
        #expect(result.auditFields["app_executable_path"]?.isEmpty == false)
        #expect(task.status == .failed)
        #expect(run.stopReason == "capability_runtime_resources_missing")
        #expect(task.events.contains { $0.type == "error" && $0.payload.contains("Jira") && $0.payload.contains("connector") })
    }

    @Test("Capability preflight ignores stale package skill snapshots")
    func capabilityPreflightIgnoresStalePackageSkillSnapshots() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Email", primaryPath: NSTemporaryDirectory())
        let jiraSkill = Skill(name: "Jira Agent", allowedTools: ["Read", "Bash"])
        jiraSkill.workspace = workspace

        let jiraConnector = Connector(
            name: "Jira",
            serviceType: "jira",
            connectorDescription: "Jira REST API",
            baseURL: "https://example.atlassian.net",
            authMethod: "none"
        )
        jiraConnector.workspace = workspace
        jiraConnector.skill = jiraSkill

        let task = AgentTask(
            title: "Summarize email",
            goal: "Summarize my emails from today",
            workspace: workspace
        )
        task.skills = [jiraSkill]
        task.skillSnapshots = [
            SkillSnapshotConfig(
                id: UUID().uuidString,
                name: "GitHub Agent",
                icon: "chevron.left.forwardslash.chevron.right",
                description: "Stale GitHub capability snapshot",
                allowedTools: ["Read", "Bash"],
                disallowedTools: [],
                customTools: [],
                behaviorInstructions: "Use GitHub CLI for GitHub work.",
                environmentKeys: [],
                environmentValues: [],
                isGlobal: false,
                connectorIDs: nil,
                localToolIDs: nil,
                connectorSnapshots: nil,
                localToolSnapshots: nil,
                createdAt: Date(),
                updatedAt: Date()
            )
        ]
        task.status = .running
        let run = TaskRun(task: task)
        context.insert(workspace)
        context.insert(jiraSkill)
        context.insert(jiraConnector)
        context.insert(task)
        context.insert(run)
        try context.save()

        let result = AgentRuntimeLaunchPreflight.preflightCapabilitiesBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: context,
            phase: "resume"
        )

        #expect(result.status == .capabilityRuntimeResourcesPassed)
        #expect(result.didPass)
        #expect(result.auditFields["diagnostic_result"] == "capabilityRuntimeResourcesPassed")
        #expect(task.status == .running)
        #expect(run.status == .running)
        #expect(run.stopReason.isEmpty)
        #expect(!task.events.contains { $0.type == "error" && $0.payload.contains("GitHub") })
    }

    @Test("Capability preflight launches past an unverified prerequisite and records it")
    func capabilityPreflightRecordsUnverifiedPrerequisites() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Google Cloud", primaryPath: NSTemporaryDirectory())
        let task = AgentTask(title: "Query BigQuery", goal: "Count the rows", workspace: workspace)
        task.status = .running
        let run = TaskRun(task: task)
        context.insert(workspace)
        context.insert(task)
        context.insert(run)
        try context.save()

        let result = AgentRuntimeLaunchPreflight.preflightCapabilitiesBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            prerequisiteStatuses: [
                CommonCLIPrerequisites.gcloud.id: .unverified(
                    path: "/opt/homebrew/bin/gcloud",
                    detail: "No answer within 20s; not verified"
                ),
                CommonCLIPrerequisites.gcloudAuth.id: .healthy(
                    path: "/opt/homebrew/bin/gcloud",
                    version: "user@example.invalid"
                )
            ]
        )

        #expect(result.status == .capabilityRuntimeResourcesPassed)
        #expect(result.auditFields["unverified_prerequisites"] == CommonCLIPrerequisites.gcloud.id)
        #expect(task.status == .running)
        #expect(run.stopReason.isEmpty)
    }

    @Test("Only a required host tool blocks the launch when its helper is missing")
    func onlyRequiredHostControlToolBlocksLaunchWhenHelperMissing() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let hostControlHelper = (RuntimePathResolver.astraToolsPath as NSString)
            .appendingPathComponent("astra-host-control")

        func makeJiraTask(goal: String) throws -> (AgentTask, TaskRun) {
            let workspace = Workspace(name: "Jira", primaryPath: NSTemporaryDirectory())
            let skill = Skill(name: "Jira Agent", allowedTools: ["Read"])
            skill.workspace = workspace
            let connector = Connector(
                name: "Jira",
                serviceType: "jira",
                connectorDescription: "Jira REST API",
                baseURL: "https://example.atlassian.net",
                authMethod: "none"
            )
            connector.workspace = workspace
            connector.skill = skill
            let task = AgentTask(title: "Jira", goal: goal, workspace: workspace, runtime: .claudeCode)
            task.skills = [skill]
            task.status = .running
            let run = TaskRun(task: task)
            for model in [workspace, skill, connector, task, run] as [any PersistentModel] {
                context.insert(model)
            }
            try context.save()
            return (task, run)
        }

        // Offered: the turn never says "Jira", so the host-control server is
        // materialized for a route this turn did not ask for. A capability the
        // turn never asked for must not be able to abort the run.
        let (offeredTask, offeredRun) = try makeJiraTask(goal: "Summarize my emails from today")
        let offered = AgentRuntimeLaunchPreflight.preflightCapabilitiesBeforeLaunchResult(
            task: offeredTask,
            run: offeredRun,
            modelContext: context,
            phase: "run",
            mcpIsExecutableFile: { $0 != hostControlHelper }
        )
        #expect(offered.didPass)
        #expect(offered.status == .capabilityRuntimeResourcesPassed)
        #expect(offeredTask.status == .running)
        #expect(offeredRun.stopReason.isEmpty)

        // Required: the turn names Jira, so the run cannot honestly proceed
        // without the route it was told it has.
        let (requiredTask, requiredRun) = try makeJiraTask(goal: "Read ASTRA-123 in Jira")
        let required = AgentRuntimeLaunchPreflight.preflightCapabilitiesBeforeLaunchResult(
            task: requiredTask,
            run: requiredRun,
            modelContext: context,
            phase: "run",
            contextText: "Read ASTRA-123 in Jira",
            mcpIsExecutableFile: { $0 != hostControlHelper }
        )
        #expect(!required.didPass)
        #expect(required.reason == "mcp_server_executable_missing")
        #expect(required.detail?.contains("astra_host") == true)
        #expect(requiredTask.status == .failed)
        #expect(requiredRun.stopReason == "mcp_server_executable_missing")
    }

    @Test("Docker workspace preflight blocks when bundled workspace helper is missing")
    func dockerWorkspacePreflightBlocksMissingWorkspaceHelper() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-docker-preflight-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let workspace = Workspace(name: "Docker", primaryPath: root.path)
        let task = AgentTask(
            title: "Summarize",
            goal: "Summarize files",
            workspace: workspace,
            runtime: .claudeCode
        )
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
            id: "image:workspace",
            kind: .dockerImage,
            displayName: "Workspace Image",
            image: "astra/workspace:latest"
        ))
        task.status = .running
        let run = TaskRun(task: task)
        context.insert(workspace)
        context.insert(task)
        context.insert(run)

        let result = AgentRuntimeLaunchPreflight.preflightCapabilitiesBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            mcpIsExecutableFile: { path in
                path != (RuntimePathResolver.astraToolsPath as NSString).appendingPathComponent("astra-workspace")
            }
        )

        #expect(result.status == .capabilityRuntimeResourcesMissing)
        #expect(!result.didPass)
        #expect(result.reason == "mcp_server_executable_missing")
        #expect(result.detail?.contains("astra_workspace") == true)
        #expect(result.detail?.contains("astra-workspace") == true)
        #expect(task.status == .failed)
        #expect(run.status == .failed)
        #expect(run.stopReason == "mcp_server_executable_missing")
        #expect(task.events.contains { $0.type == "error" && $0.payload.contains("astra-workspace") })
    }

    @Test("Docker image preflight skips Host tasks without probing Docker")
    func dockerImagePreflightSkipsHostTasks() async throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Host", primaryPath: NSTemporaryDirectory())
        let task = AgentTask(title: "Host task", goal: "Inspect files", workspace: workspace, runtime: .claudeCode)
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(.host)
        task.status = .running
        let run = TaskRun(task: task)
        context.insert(workspace)
        context.insert(task)
        context.insert(run)
        let checker = RecordingDockerImageReadinessChecker(result: DockerImageReadiness(
            image: "unused:latest",
            state: .missing,
            imageID: nil,
            detail: "missing"
        ))

        let result = await AgentRuntimeLaunchPreflight.preflightDockerImageBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            imageReadinessChecker: checker
        )

        #expect(result.didPass)
        #expect(result.status == .dockerImageAvailabilityPassed)
        #expect(result.auditFields["result"] == "skipped_host_environment")
        #expect(await checker.checkedImages().isEmpty)
        #expect(task.status == .running)
        #expect(run.status == .running)
        #expect(run.stopReason.isEmpty)
    }

    @Test("Docker image preflight blocks missing selected image before provider launch")
    func dockerImagePreflightBlocksMissingImage() async throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Docker", primaryPath: NSTemporaryDirectory())
        let task = AgentTask(title: "Docker task", goal: "Inspect files", workspace: workspace, runtime: .claudeCode)
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
            id: "image:missing",
            kind: .dockerImage,
            displayName: "Missing Image",
            image: "astra/missing:latest"
        ))
        task.status = .running
        let run = TaskRun(task: task)
        context.insert(workspace)
        context.insert(task)
        context.insert(run)
        let checker = RecordingDockerImageReadinessChecker(result: DockerImageReadiness(
            image: "astra/missing:latest",
            state: .missing,
            imageID: nil,
            detail: "Docker image astra/missing:latest is not loaded on this Mac."
        ))

        let result = await AgentRuntimeLaunchPreflight.preflightDockerImageBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            imageReadinessChecker: checker,
            localDockerEndpoint: { nil }
        )

        #expect(!result.didPass)
        #expect(result.status == .dockerImageAvailabilityFailed)
        #expect(result.reason == TaskRunStopReason.dockerImageUnavailable.rawValue)
        #expect(result.auditFields["result"] == "image_missing")
        #expect(await checker.checkedImages() == ["astra/missing:latest"])
        #expect(task.status == .failed)
        #expect(run.status == .failed)
        #expect(run.stopReason == TaskRunStopReason.dockerImageUnavailable.rawValue)
        #expect(task.events.contains {
            $0.type == "error" &&
                $0.payload.contains("Docker image preflight stopped this task") &&
                $0.payload.contains("astra/missing:latest") &&
                $0.payload.contains("In Details, choose where the task runs")
        })
        let launchBlockEvent = try #require(task.events.first {
            $0.type == TaskEventTypes.System.runtimeLaunchBlocked.rawValue
        })
        let launchBlock = try #require(TaskRunLaunchBlockPayload.decode(from: launchBlockEvent.payload))
        #expect(launchBlock.kind == .dockerImageUnavailable)
        #expect(launchBlock.dockerImage == "astra/missing:latest")
        #expect(launchBlock.dockerReadinessState == DockerImageReadinessState.missing.rawValue)
    }

    @Test("An image that is not here yet passes: the launch builds or downloads it on the Docker found now")
    func dockerImagePreflightLeavesAMissingImageToTheLaunch() async throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Docker", primaryPath: NSTemporaryDirectory())
        let task = AgentTask(title: "Docker task", goal: "Inspect files", workspace: workspace, runtime: .claudeCode)
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
            id: "image:missing", kind: .dockerImage, displayName: "Missing Image", image: "astra/missing:latest"
        ))
        task.status = .running
        let run = TaskRun(task: task)
        context.insert(workspace)
        context.insert(task)
        context.insert(run)
        let checker = RecordingDockerImageReadinessChecker(result: DockerImageReadiness(
            image: "astra/missing:latest", state: .missing, imageID: nil, detail: "not loaded"
        ))

        let result = await AgentRuntimeLaunchPreflight.preflightDockerImageBeforeLaunchResult(
            task: task, run: run, modelContext: context, phase: "run",
            imageReadinessChecker: checker, localDockerEndpoint: { "unix:///tmp/here.sock" }
        )

        #expect(result.didPass)
        #expect(result.localDockerEndpoint == "unix:///tmp/here.sock")
        #expect(result.auditFields["result"] == "image_prepared_at_launch")
        #expect(run.status == .running)
    }

    @Test("Docker image preflight classifies a listed but unresolvable tag for repair")
    func dockerImagePreflightClassifiesBrokenTag() async throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Docker", primaryPath: NSTemporaryDirectory())
        let image = "astra-starr-data-lake:latest"
        let imageID = "sha256:" + String(repeating: "a", count: 64)
        let task = AgentTask(title: "Docker task", goal: "Inspect files", workspace: workspace, runtime: .claudeCode)
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
            id: "image:\(image)",
            kind: .dockerImage,
            displayName: "STARR image",
            image: image
        ))
        task.status = .running
        let run = TaskRun(task: task)
        context.insert(workspace)
        context.insert(task)
        context.insert(run)
        let checker = RecordingDockerImageReadinessChecker(result: DockerImageReadiness(
            image: image,
            state: .listedButUnresolvable,
            imageID: imageID,
            detail: "Docker lists \(image), but cannot resolve that tag."
        ))

        let result = await AgentRuntimeLaunchPreflight.preflightDockerImageBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            imageReadinessChecker: checker
        )

        #expect(!result.didPass)
        #expect(result.reason == TaskRunStopReason.dockerImageUnavailable.rawValue)
        #expect(result.auditFields["result"] == "image_tag_unresolvable")
        let blockEvent = try #require(task.events.first {
            $0.type == TaskEventTypes.System.runtimeLaunchBlocked.rawValue
        })
        let block = try #require(TaskRunLaunchBlockPayload.decode(from: blockEvent.payload))
        #expect(block.title == "Docker image tag needs repair")
        #expect(block.dockerImageID == imageID)
    }

    @Test("Docker image preflight passes when selected image is loaded")
    func dockerImagePreflightPassesAvailableImage() async throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Docker", primaryPath: NSTemporaryDirectory())
        let task = AgentTask(title: "Docker task", goal: "Inspect files", workspace: workspace, runtime: .claudeCode)
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
            id: "image:loaded",
            kind: .dockerImage,
            displayName: "Loaded Image",
            image: "astra/loaded:latest"
        ))
        task.status = .running
        let run = TaskRun(task: task)
        context.insert(workspace)
        context.insert(task)
        context.insert(run)
        let checker = RecordingDockerImageReadinessChecker(result: DockerImageReadiness(
            image: "astra/loaded:latest",
            state: .ready,
            imageID: "sha256:abc",
            detail: "ready",
            localDockerEndpoint: "unix:///Users/me/.colima/default/docker.sock"
        ))

        let result = await AgentRuntimeLaunchPreflight.preflightDockerImageBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            imageReadinessChecker: checker
        )

        #expect(result.didPass)
        #expect(result.status == .dockerImageAvailabilityPassed)
        #expect(result.auditFields["result"] == "image_available")
        #expect(result.auditFields["container_image"] == "astra/loaded:latest")
        #expect(result.auditFields["container_image_id"] == "sha256:abc")
        #expect(result.localDockerEndpoint == "unix:///Users/me/.colima/default/docker.sock")
        #expect(result.auditFields["docker_endpoint"] == "reported_local_socket")
        #expect(await checker.checkedImages() == ["astra/loaded:latest"])
        #expect(task.status == .running)
        #expect(run.status == .running)
        #expect(run.stopReason.isEmpty)
    }

    @Test("Remote workspace preflight records SSH diagnostics and writes no conversation note")
    func remoteWorkspacePreflightRecordsSSHDiagnosticsOutsideTheConversation() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-remote-preflight-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        SSHConnectionManager.save([
            SSHConnection(
                name: "alvaro-pcornet-backup",
                host: "alvaro-pcornet-backup-20250117-004956",
                user: "alvaro1",
                keyPath: "~/.ssh/google_compute_engine",
                configAlias: "alvaro-pcornet-backup"
            )
        ], workspacePath: root.path)

        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "PCORnet", primaryPath: root.path)
        let task = AgentTask(title: "Start server", goal: "Start the remote server", workspace: workspace, runtime: .copilotCLI)
        let run = TaskRun(task: task)
        context.insert(workspace)
        context.insert(task)
        context.insert(run)

        let result = AgentRuntimeLaunchPreflight.preflightRemoteWorkspaceBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            runtime: .copilotCLI
        )

        #expect(result.didPass)
        #expect(result.status == .remoteWorkspacePreflightPassed)
        #expect(result.auditFields["result"] == "ssh_connections_detected")
        #expect(result.auditFields["ssh_connection_count"] == "1")
        #expect(result.auditFields["ssh_config_alias_count"] == "1")
        #expect(result.auditFields["provider_path_access_expected"] == "true")

        #expect(result.auditFields["ssh_connection_names"]?.contains("alvaro-pcornet-backup") == true)
        #expect(result.detail == "alvaro-pcornet-backup")

        // The check passed: it is diagnostic context for the log. A note in
        // the conversation would repeat on every turn of the task.
        let events = try context.fetch(FetchDescriptor<TaskEvent>())
        #expect(events.isEmpty)
    }

    @Test("Remote workspace preflight is silent for local-only workspaces")
    func remoteWorkspacePreflightIsSilentForLocalOnlyWorkspaces() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-local-preflight-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Local", primaryPath: root.path)
        let task = AgentTask(title: "Local task", goal: "Inspect local files", workspace: workspace, runtime: .copilotCLI)
        let run = TaskRun(task: task)
        context.insert(workspace)
        context.insert(task)
        context.insert(run)

        let result = AgentRuntimeLaunchPreflight.preflightRemoteWorkspaceBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            runtime: .copilotCLI
        )

        #expect(result.didPass)
        #expect(result.status == .remoteWorkspacePreflightPassed)
        #expect(result.auditFields["result"] == "no_ssh_connections")
        #expect(try context.fetch(FetchDescriptor<TaskEvent>()).isEmpty)
    }
}

@Suite("Agent Runtime Run Persistence")
@MainActor
struct AgentRuntimeRunPersistenceTests {
    @Test("Fields summarize only events for the persisted run")
    func fieldsSummarizeRunScopedEvents() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Task", goal: "Goal")
        let run = TaskRun(task: task)
        let otherRun = TaskRun(task: task)
        run.status = .completed
        run.stopReason = "completed"
        run.exitCode = 0
        run.setOutput("done")
        run.inputTokens = 7
        run.outputTokens = 11
        run.providerVersion = "test-provider"
        run.appendFileChange(StoredFileChange(from: FileChange(
            path: "/tmp/result.txt",
            changeType: .write,
            content: "done",
            oldString: nil,
            newString: nil,
            timestamp: Date()
        )))
        context.insert(task)
        context.insert(run)
        context.insert(otherRun)
        context.insert(TaskEvent(task: task, type: "agent.response", payload: "A", run: run))
        context.insert(TaskEvent(task: task, type: "agent.thinking", payload: "B", run: run))
        context.insert(TaskEvent(task: task, type: "tool.use", payload: "C", run: run))
        context.insert(TaskEvent(task: task, type: "tool.result", payload: "D", run: run))
        context.insert(TaskEvent(task: task, type: "error", payload: "E", run: run))
        context.insert(TaskEvent(task: task, type: "agent.response", payload: "Other", run: otherRun))

        let fields = AgentRuntimeRunPersistence.fields(task: task, run: run, phase: "run")

        #expect(fields["phase"] == "run")
        #expect(fields["run_status"] == "completed")
        #expect(fields["run_stop_reason"] == "completed")
        #expect(fields["exit_code"] == "0")
        #expect(fields["run_output_chars"] == "4")
        #expect(fields["response_event_count"] == "1")
        #expect(fields["thinking_event_count"] == "1")
        #expect(fields["tool_use_event_count"] == "1")
        #expect(fields["tool_result_event_count"] == "1")
        #expect(fields["error_event_count"] == "1")
        #expect(fields["run_event_count"] == "5")
        #expect(fields["file_changes"] == "1")
        #expect(fields["tokens_input"] == "7")
        #expect(fields["tokens_output"] == "11")
        #expect(fields["provider_version"] == "test-provider")
    }

    @Test("Run telemetry follows pending event edits without counting another turn")
    func fieldsFollowPendingRunEvidence() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Telemetry", goal: "Preserve event counts")
        let run = TaskRun(task: task)
        let olderRun = TaskRun(task: task)
        context.insert(task)
        context.insert(run)
        context.insert(olderRun)
        let response = TaskEvent(task: task, type: "agent.response", payload: "current", run: run)
        context.insert(response)
        context.insert(TaskEvent(task: task, type: "error", payload: "older", run: olderRun))
        context.insert(TaskEvent(task: task, type: "tool.use", payload: "unbound"))
        try context.save()

        let future = TaskEvent(task: task, type: "provider.future", payload: "pending", run: run)
        context.insert(future)
        let pending = AgentRuntimeRunPersistence.fields(task: task, run: run, phase: "run")
        #expect(pending["event_count"] == "4")
        #expect(pending["run_event_count"] == "2")
        #expect(pending["response_event_count"] == "1")
        #expect(pending["error_event_count"] == "0")
        #expect(pending["tool_use_event_count"] == "0")
        try context.save()

        response.run = olderRun
        #expect(AgentRuntimeRunPersistence.fields(task: task, run: run, phase: "run")["run_event_count"] == "1")
        context.rollback()
        #expect(AgentRuntimeRunPersistence.fields(task: task, run: run, phase: "run")["run_event_count"] == "2")
        context.delete(future)
        #expect(AgentRuntimeRunPersistence.fields(task: task, run: run, phase: "run")["run_event_count"] == "1")
        context.rollback()
        #expect(AgentRuntimeRunPersistence.fields(task: task, run: run, phase: "run")["run_event_count"] == "2")
    }

    @Test("Finalize records terminal completion and unread state")
    func finalizePersistsTerminalState() async throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Task", goal: "Goal")
        let run = TaskRun(task: task)
        task.status = .completed
        run.status = .completed
        let oversizedOutputCount = TaskRunOutputCap.headByteLimit + TaskRunOutputCap.tailByteLimit + 128
        run.setOutput(String(repeating: "x", count: oversizedOutputCount))
        context.insert(task)
        context.insert(run)

        await AgentRuntimeRunPersistence.finalizeAndPersist(
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            handoffDiscoveredFiles: []
        )

        #expect(task.completedAt != nil)
        #expect(task.unreadAt != nil)
        #expect(task.updatedAt <= Date())
        #expect(run.output.count < oversizedOutputCount)
        #expect(run.output.contains(TaskRunOutputCap.elisionMarker))
    }

    @Test("Finalization phase telemetry contains only fixed operational fields")
    func finalizationPhaseTelemetryIsPrivacySafe() {
        let task = AgentTask(title: "Sensitive title", goal: "Sensitive goal")
        let run = TaskRun(task: task)
        run.setOutput("Sensitive provider output")
        task.status = .completed
        run.status = .completed

        let traceID = AgentRuntimeRunPersistence.traceID(for: run)
        let fields = AgentRuntimeRunPersistence.finalizationPhaseFields(
            phase: "artifact_reconciliation",
            task: task,
            run: run,
            traceID: traceID
        )
        let parentFields = AgentRuntimeRunPersistence.finalizationParentFields(
            ["task_id": fields["task_id"]!],
            traceID: traceID
        )

        #expect(fields["phase"] == "artifact_reconciliation")
        #expect(fields["task_status"] == "completed")
        #expect(fields["run_status"] == "completed")
        #expect(fields["task_id"]?.count == 8)
        #expect(fields["run_id"]?.count == 8)
        #expect(fields["trace_id"] == traceID)
        #expect(LogSanitizer.sanitizeFields(fields)["trace_id"] == traceID)
        #expect(FeedbackEvidenceSanitizer.sanitize(traceID, maximumBytes: 1_000).text == traceID)
        #expect(parentFields["trace_id"] == fields["trace_id"])
        #expect(fields["title"] == nil)
        #expect(fields["goal"] == nil)
        #expect(fields["output"] == nil)
    }

    @Test("Record session turn writes session history in task folder")
    func recordSessionTurnWritesHistory() throws {
        let root = NSTemporaryDirectory() + "runtime-history-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)

        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "History", primaryPath: root)
        let task = AgentTask(title: "History Task", goal: "Goal", workspace: workspace)
        let run = TaskRun(task: task)
        run.setOutput("assistant output")
        run.tokensUsed = 12
        run.costUSD = 0.25
        context.insert(workspace)
        context.insert(task)
        context.insert(run)

        AgentRuntimeRunPersistence.recordSessionTurn(
            task: task,
            run: run,
            message: "user message"
        )

        let historyPath = SessionHistoryManager.historyPath(taskFolder: TaskWorkspaceAccess(task: task).taskFolder)
        let history = try String(contentsOfFile: historyPath, encoding: .utf8)
        #expect(history.contains("History Task"))
        #expect(history.contains("user message"))
        #expect(history.contains("assistant output"))
    }
}

@Suite("Agent process result")
struct AgentProcessResultTests {
    @Test("Late session failure preserves charged usage and permission evidence", arguments: [false, true])
    func ownershipObservationsPreserveEvidence(failed: Bool) {
        let process = RuntimeProcessIdentity(pid: Int32.max, startedSeconds: 1, startedMicroseconds: 1)
        let proof = RuntimeExecutionStopProof(executionID: UUID(), process: process, reaped: true,
            processGroupEmpty: true, toolsStopped: true, remoteWorkExcluded: true, capturedAt: Date())
        var original = AgentProcessResult(exitCode: 0)
        original.executionStopProof = proof
        original.executionTokensSpent = 321
        original.executionTurnsSpent = 2
        original.executionSecondsSpent = 4
        let result = original.applyingOwnershipObservations(nativeSessionFailure: failed ? "Occupied session" : nil,
            supervisionTokens: 50, acknowledgedPermissions: ["acknowledged"], writtenPermissions: ["written"])
        #expect(result.executionTokensSpent == 321 && result.executionTurnsSpent == 2 && result.executionSecondsSpent == 4)
        #expect(result.supervisionReservedTokens == 50)
        #expect(result.acknowledgedPermissionRequestIDs == ["acknowledged"] && result.writtenPermissionRequestIDs == ["written"])
        #expect(result.executionStopProof?.toolsStopped == !failed)
        #expect(result.executionStopProof?.process == process && result.executionStopProof?.executionID == proof.executionID)
        #expect(result.runtimeStopped == failed)
        if !failed { #expect(result.executionStopProof == proof) }
    }

    @Test("Every stop ASTRA forces counts as one, whatever the exit code; a reap after the turn ended does not")
    func stoppedByASTRACoversEveryForcedStop() {
        let forced = [
            AgentProcessResult(exitCode: 0, runtimeStopReason: "provider_active_tool_stalled"),
            AgentProcessResult(exitCode: 0, timedOut: true),
            AgentProcessResult(exitCode: 0, policyViolation: true),
            AgentProcessResult(exitCode: 0, policyApprovalRequired: true),
            AgentProcessResult(exitCode: 0, budgetExceeded: true),
            AgentProcessResult(exitCode: 0, repetitionKilled: true),
            AgentProcessResult(exitCode: 0, maxTurnsExceeded: true)
        ]
        for result in forced {
            #expect(result.stoppedByASTRA)
        }

        #expect(!AgentProcessResult(exitCode: 0).stoppedByASTRA)
        #expect(!AgentProcessResult(exitCode: 1).stoppedByASTRA)
        #expect(!AgentProcessResult(exitCode: 0, runtimeStopReason: "").stoppedByASTRA)
        let reaped = AgentProcessResult(exitCode: 143, terminatedAfterTerminalProgress: true)
        #expect(!reaped.stoppedByASTRA)
        #expect(reaped.exitCode == 0)
    }
}

@Suite("Agent Runtime Budget Policy")
@MainActor
struct AgentRuntimeBudgetPolicyTests {
    @Test("Hard stop prompt budget failure prevents launch")
    func hardStopPromptBudgetFailurePreventsLaunch() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Budget", goal: "Goal", tokenBudget: 1)
        let run = TaskRun(task: task)
        context.insert(task)
        context.insert(run)

        let allowed = AgentRuntimeBudgetPolicy.enforcePromptBudgetIfNeeded(
            prompt: "small",
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            runtime: .claudeCode,
            budgetEnforcementMode: .hardStop
        )

        #expect(!allowed)
        #expect(task.status == .budgetExceeded)
        #expect(run.status == .budgetExceeded)
        #expect(run.stopReason == "max_budget_reached")
        #expect(run.completedAt != nil)
        #expect(task.unreadAt != nil)
        #expect(task.events.contains { $0.type == "budget.exceeded" && $0.run?.id == run.id })
    }

    @Test("Warning prompt budget records warning and allows launch")
    func warningPromptBudgetRecordsWarningAndAllowsLaunch() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Budget", goal: "Goal", tokenBudget: 1)
        let run = TaskRun(task: task)
        context.insert(task)
        context.insert(run)

        // The prompt itself exceeds the budget — an actionable overage, so the
        // warning fires even though enforcement is advisory.
        let allowed = AgentRuntimeBudgetPolicy.enforcePromptBudgetIfNeeded(
            prompt: "this prompt is long enough on its own to exceed the tiny budget",
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            runtime: .claudeCode,
            budgetEnforcementMode: .warning
        )

        #expect(allowed)
        #expect(task.status == .draft)
        #expect(run.status == .running)
        #expect(task.events.contains { $0.type == "budget.warning" && $0.run?.id == run.id })
        #expect(!task.events.contains { $0.type == "budget.exceeded" })
    }

    @Test("Warning mode suppresses budget notice when only launch overhead exceeds the budget")
    func warningModeSuppressesLaunchOverheadFloorNotice() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        // Default-sized budget; the prompt fits well within it on its own.
        let task = AgentTask(title: "Budget", goal: "Goal", tokenBudget: 100_000)
        let run = TaskRun(task: task)
        context.insert(task)
        context.insert(run)

        // claude_code's fixed launch overhead (120k) alone exceeds the 100k budget,
        // but the prompt is tiny — this is the unavoidable platform floor, not task
        // work, so advisory Warning mode must not emit a per-task budget event.
        let allowed = AgentRuntimeBudgetPolicy.enforcePromptBudgetIfNeeded(
            prompt: "small prompt",
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            runtime: .claudeCode,
            budgetEnforcementMode: .warning
        )

        #expect(allowed)
        #expect(task.status == .draft)
        #expect(run.status == .running)
        #expect(!task.events.contains { $0.type == "budget.warning" })
        #expect(!task.events.contains { $0.type == "budget.exceeded" })
    }

    @Test("Warning mode records budget notice when prompt contributes to launch overage")
    func warningModeRecordsNoticeWhenPromptContributesToLaunchOverage() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Budget", goal: "Goal", tokenBudget: 200_000)
        let run = TaskRun(task: task)
        context.insert(task)
        context.insert(run)

        // The 190k-token prompt fits under the 200k task budget, and Claude Code's
        // 120k fixed launch overhead also fits under the budget. The combined
        // estimate is still over budget, but trimming prompt context can help, so
        // Warning mode should surface the advisory budget event.
        let prompt = String(repeating: "x", count: 760_000)
        let allowed = AgentRuntimeBudgetPolicy.enforcePromptBudgetIfNeeded(
            prompt: prompt,
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            runtime: .claudeCode,
            budgetEnforcementMode: .warning
        )

        #expect(AgentProcessMonitor.estimatedTokenCount(for: prompt) == 190_000)
        #expect(allowed)
        #expect(task.status == .draft)
        #expect(run.status == .running)
        #expect(task.events.contains { $0.type == "budget.warning" && $0.run?.id == run.id })
        #expect(!task.events.contains { $0.type == "budget.exceeded" })
    }

    @Test("Disabled budget does not block launch")
    func disabledBudgetAllowsLaunch() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Budget", goal: "Goal", tokenBudget: 0)
        let run = TaskRun(task: task)
        context.insert(task)
        context.insert(run)

        let allowed = AgentRuntimeBudgetPolicy.enforcePromptBudgetIfNeeded(
            prompt: String(repeating: "x", count: 100_000),
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            runtime: .claudeCode,
            budgetEnforcementMode: .warning
        )

        #expect(allowed)
        #expect(task.status == .draft)
        #expect(run.status == .running)
        #expect(!task.events.contains { $0.type == "budget.warning" })
        #expect(!task.events.contains { $0.type == "budget.exceeded" })
    }

    /// The other half: a budget the user did set still honours Warning Only.
    /// Without this the fix reads as "ignore the preference", which is not what
    /// it says.
    @Test("A configured budget still honours warning mode before launch")
    func configuredBudgetStillWarnsBeforeLaunch() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Budget", goal: "Goal", tokenBudget: 1)
        let run = TaskRun(task: task)
        context.insert(task)
        context.insert(run)

        let allowed = AgentRuntimeBudgetPolicy.enforcePromptBudgetIfNeeded(
            prompt: "this prompt is long enough on its own to exceed the tiny budget",
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            runtime: .claudeCode,
            budgetEnforcementMode: .warning
        )

        #expect(allowed)
        #expect(task.status == .draft)
        #expect(task.events.contains { $0.type == "budget.warning" })
        #expect(!task.events.contains { $0.type == "budget.exceeded" })
    }

    @Test("Reported usage above budget is enforced only in hard stop mode")
    func reportedUsageAboveBudgetFollowsEnforcementMode() {
        let task = AgentTask(title: "Budget", goal: "Goal", tokenBudget: 10)
        task.tokensUsed = 11
        let budget = AgentRuntimeBudgetSnapshot(task: task)
        let result = AgentProcessResult(exitCode: 0)

        #expect(AgentRuntimeBudgetPolicy.hasReportedTokensAboveBudget(budget: budget))
        #expect(AgentRuntimeBudgetPolicy.shouldTreatAsBudgetExceeded(
            result: result,
            budget: budget,
            budgetEnforcementMode: .hardStop
        ))
        #expect(!AgentRuntimeBudgetPolicy.shouldTreatAsBudgetExceeded(
            result: result,
            budget: budget,
            budgetEnforcementMode: .warning
        ))
    }

    @Test("Disabled budget ignores lifetime task usage above the former ceiling")
    func disabledBudgetIgnoresLifetimeTaskUsage() {
        let task = AgentTask(title: "Budget", goal: "Goal", tokenBudget: 0)
        task.tokensUsed = 32_046_266
        let budget = AgentRuntimeBudgetSnapshot(task: task)

        #expect(budget.effectiveTokenBudget == Int.max)
        #expect(!budget.hasEnforceableBudget)
        #expect(!budget.hasReportedTokensAboveBudget)
        #expect(!AgentRuntimeBudgetPolicy.shouldTreatAsBudgetExceeded(
            result: AgentProcessResult(exitCode: 0),
            budget: budget,
            budgetEnforcementMode: .hardStop
        ))
    }

    @Test("Disabled budgets ignore budget result flags")
    func disabledBudgetsIgnoreBudgetResultFlags() {
        let disabledBudget = AgentRuntimeBudgetSnapshot(
            effectiveTokenBudget: Int.max,
            tokensUsed: 1_000_000
        )
        let result = AgentProcessResult(exitCode: 1, budgetExceeded: true)

        #expect(!disabledBudget.hasReportedTokensAboveBudget)
        #expect(!AgentRuntimeBudgetPolicy.shouldTreatAsBudgetExceeded(
            result: result,
            budget: disabledBudget,
            budgetEnforcementMode: .hardStop
        ))
    }

    @Test("Final warning records budget warning event")
    func finalWarningRecordsBudgetWarningEvent() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Budget", goal: "Goal", tokenBudget: 10)
        let run = TaskRun(task: task)
        context.insert(task)
        context.insert(run)

        AgentRuntimeBudgetPolicy.recordFinalBudgetWarningIfNeeded(
            result: AgentProcessResult(exitCode: 0, budgetWarning: true),
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            budgetEnforcementMode: .warning,
            budget: AgentRuntimeBudgetSnapshot(task: task)
        )

        #expect(task.events.contains { $0.type == "budget.warning" && $0.run?.id == run.id })
    }

    @Test("Disabled budgets suppress final budget warnings")
    func disabledBudgetsSuppressFinalBudgetWarnings() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Budget", goal: "Goal", tokenBudget: 0)
        task.tokensUsed = 1_000_000
        let run = TaskRun(task: task)
        context.insert(task)
        context.insert(run)

        AgentRuntimeBudgetPolicy.recordFinalBudgetWarningIfNeeded(
            result: AgentProcessResult(exitCode: 0, budgetWarning: true),
            task: task,
            run: run,
            modelContext: context,
            phase: "run",
            budgetEnforcementMode: .warning,
            budget: AgentRuntimeBudgetSnapshot(task: task)
        )

        #expect(!task.events.contains { $0.type == "budget.warning" })
    }
}

@Suite("Agent Runtime Stream Diagnostics")
@MainActor
struct AgentRuntimeStreamDiagnosticsTests {
    @Test("Unknown event shape fields summarize JSON shape")
    func unknownEventShapeFieldsSummarizeJSONShape() {
        let fields = AgentRuntimeStreamDiagnostics.unknownEventShapeFields(
            raw: #"{"type":"mystery","data":{"alpha":1,"beta":2},"payload":{"message":"hello"}}"#
        )

        #expect(fields["type_field"] == "mystery")
        #expect(fields["top_level_keys"] == "data,payload,type")
        #expect(fields["data_keys"] == "alpha,beta")
        #expect(fields["payload_keys"] == "message")
    }

    @Test("Unknown event shape fields fallback to raw length for non JSON")
    func unknownEventShapeFieldsFallbackToRawLength() {
        let fields = AgentRuntimeStreamDiagnostics.unknownEventShapeFields(raw: "not-json")

        #expect(fields["raw_length"] == "8")
        #expect(fields["decode_error"] == "data_corrupted")
        #expect(fields["top_level_keys"] == nil)
    }

    @Test("Unknown event shape fields report malformed top-level payload")
    func unknownEventShapeFieldsReportMalformedTopLevelPayload() {
        let fields = AgentRuntimeStreamDiagnostics.unknownEventShapeFields(raw: #"["event"]"#)

        #expect(fields["raw_length"] == "9")
        #expect(fields["decode_error"] == "type_mismatch")
        #expect(fields["top_level_keys"] == nil)
    }
}

@Suite("Agent Runtime Failure Payload")
@MainActor
struct AgentRuntimeFailurePayloadTests {
    @Test("Command not found failures include install guidance and raw tail")
    func commandNotFoundFailureIncludesInstallGuidance() {
        let task = AgentTask(title: "Failure", goal: "Goal")
        let payload = AgentRuntimeFailurePayload.enriched(
            prefix: "Agent exited with code 127.",
            rawError: "zsh: command not found: gcloud",
            task: task
        )

        #expect(payload.contains("Agent exited with code 127."))
        #expect(payload.contains("gcloud"))
        #expect(payload.contains("PATH"))
        #expect(payload.contains("Raw error:"))
    }

    @Test("Unrecognized failures keep prefix and raw error")
    func unrecognizedFailureKeepsRawError() {
        let task = AgentTask(title: "Failure", goal: "Goal")
        let payload = AgentRuntimeFailurePayload.enriched(
            prefix: "Agent exited with code 1.",
            rawError: "plain stderr",
            task: task
        )

        #expect(payload == "Agent exited with code 1. plain stderr")
    }
}

@Suite("Runtime Permission Approval Gate")
@MainActor
struct RuntimePermissionApprovalGateTests {
    /// Task 5FB5E95B: five runs, five approval cards, five identical 403s.
    /// The gate has to refuse the card for a denial no approval can lift.
    @Test("A provider-side denial does not raise an approval card")
    func providerDenialDoesNotPause() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Vertex", goal: "Goal")
        let run = TaskRun(task: task)
        context.insert(task)
        context.insert(run)

        let diagnostic = AgentRuntimeFailureDiagnostic.classify(
            runtime: .claudeCode,
            model: "claude-opus-4-6",
            exitCode: 1,
            rawError: #"Failed to authenticate. API Error: 403 {"error":{"status":"PERMISSION_DENIED"}}"#,
            providerVersion: "claude 1.0.0",
            stream: nil
        )

        #expect(diagnostic.category == .permissionDenied)
        #expect(RuntimePermissionApprovalGate.shouldPause(
            failureDiagnostic: diagnostic,
            task: task,
            run: run
        ) == false)
    }

    /// Task BA13BF87: agy lost its Vertex stream when the machine's address
    /// changed mid-request. Go names the socket operation and never says
    /// "network", so this fell through to a bare "exited with code 3".
    @Test("A dropped provider socket is a network failure, not a process failure")
    func droppedSocketIsANetworkFailure() {
        let diagnostic = AgentRuntimeFailureDiagnostic.classify(
            runtime: .antigravityCLI,
            model: "gemini-3.8-flash-high",
            exitCode: 3,
            rawError: #"error: agent executor error: generating and executing: request failed: Post "https://aiplatform.googleapis.com/v1/projects/p/locations/global/publishers/google/models/gemini-3.8-flash:streamGenerateContent?alt=sse": read tcp 10.130.200.188:59810->142.251.218.106:443: read: can't assign requested address AGY_ERROR: {"status":"UNKNOWN","error_code":2,"code_kind":"grpc","retryable":false}"#,
            providerVersion: nil,
            stream: nil
        )

        #expect(diagnostic.category == .networkFailed)
        #expect(diagnostic.isApprovableRuntimePermission == false)
    }

    /// A bare `broken pipe` is a local EPIPE (a tool writing to a closed pipe) as
    /// often as a dropped connection, so it must not read as a network failure on
    /// its own; the socket form (`write tcp …: broken pipe`) still does.
    @Test("A local broken pipe is not a network failure, a socket one is")
    func brokenPipeNeedsASocketOperation() {
        func category(_ raw: String) -> AgentRuntimeFailureCategory {
            AgentRuntimeFailureDiagnostic.classify(
                runtime: .antigravityCLI, model: "m", exitCode: 1, rawError: raw,
                providerVersion: nil, stream: nil
            ).category
        }
        #expect(category("bash: echo: write error: Broken pipe") != .networkFailed)
        #expect(category(#"Post "https://x": write tcp 10.0.0.1:5->1.1.1.1:443: write: broken pipe"#) == .networkFailed)
    }

    @Test("A local approval prompt still raises an approval card")
    func localApprovalPromptStillPauses() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Copilot", goal: "Goal")
        let run = TaskRun(task: task)
        context.insert(task)
        context.insert(run)

        let diagnostic = AgentRuntimeFailureDiagnostic.classify(
            runtime: .copilotCLI,
            model: "gpt-5",
            exitCode: 15,
            rawError: "Copilot is waiting for a permission approval ASTRA cannot answer directly: Allow access to these paths? (y/n):",
            providerVersion: "GitHub Copilot CLI 0.0.342",
            stream: nil
        )

        #expect(RuntimePermissionApprovalGate.shouldPause(
            failureDiagnostic: diagnostic,
            task: task,
            run: run
        ))
    }

    /// The structured signal is unambiguous — the runtime asked for something —
    /// so narrowing the keyword branch must not narrow this one with it.
    @Test("A structured permission.denied event still pauses even for a provider-side denial")
    func structuredPermissionEventStillPauses() throws {
        let container = try makeRuntimeComponentContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Vertex", goal: "Goal")
        let run = TaskRun(task: task)
        context.insert(task)
        context.insert(run)
        context.insert(TaskEvent(task: task, type: "permission.denied", payload: "Bash", run: run))

        let diagnostic = AgentRuntimeFailureDiagnostic.classify(
            runtime: .claudeCode,
            model: "claude-opus-4-6",
            exitCode: 1,
            rawError: #"API Error: 403 {"error":{"status":"PERMISSION_DENIED"}}"#,
            providerVersion: "claude 1.0.0",
            stream: nil
        )

        #expect(diagnostic.isApprovableRuntimePermission == false)
        #expect(RuntimePermissionApprovalGate.shouldPause(
            failureDiagnostic: diagnostic,
            task: task,
            run: run
        ))
    }
}
