import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
import ASTRACore

private func makeRuntimeIntegrityContainer() throws -> ModelContainer {
    let schema = ASTRASchema.current
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    return try ModelContainer(for: schema, migrationPlan: ASTRAMigrationPlan.self, configurations: [config])
}

@Suite("CapabilityRuntimeIntegrityServiceTests")
@MainActor
struct CapabilityRuntimeIntegrityServiceTests {
    @Test("provider launch scope ignores irrelevant enabled package resources")
    func providerLaunchScopeIgnoresIrrelevantEnabledPackageResources() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let jiraPackage = try #require(PluginCatalog.builtInPackages.first { $0.id == "jira-workflow" })

        let workspace = Workspace(name: "Artifact With Jira Enabled", primaryPath: "/tmp/artifact-jira-enabled")
        workspace.testEnabledCapabilityIDs = [jiraPackage.id]
        context.insert(workspace)
        let task = AgentTask(
            title: "Create an HTML demo",
            goal: "create a standalone HTML and JavaScript page for a puzzle",
            workspace: workspace
        )
        context.insert(task)
        try context.save()

        let scopedIssues = CapabilityRuntimeIntegrityService.issues(
            for: task,
            packages: [jiraPackage],
            checkExecutables: false,
            scope: .providerLaunch(contextText: task.goal)
        )
        let fullInventoryIssues = CapabilityRuntimeIntegrityService.issues(
            for: task,
            packages: [jiraPackage],
            checkExecutables: false
        )

        #expect(scopedIssues.isEmpty)
        #expect(!fullInventoryIssues.isEmpty)
    }

    @Test("provider launch scope still blocks relevant enabled package resources")
    func providerLaunchScopeStillBlocksRelevantEnabledPackageResources() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let jiraPackage = try #require(PluginCatalog.builtInPackages.first { $0.id == "jira-workflow" })

        let workspace = Workspace(name: "Relevant Jira Enabled", primaryPath: "/tmp/relevant-jira-enabled")
        workspace.testEnabledCapabilityIDs = [jiraPackage.id]
        context.insert(workspace)
        let task = AgentTask(
            title: "Use Jira",
            goal: "List Jira tickets for STAR",
            workspace: workspace
        )
        context.insert(task)
        try context.save()

        let issues = CapabilityRuntimeIntegrityService.issues(
            for: task,
            packages: [jiraPackage],
            checkExecutables: false,
            scope: .providerLaunch(contextText: task.goal)
        )

        #expect(issues.contains { $0.source == .enabledPackage && $0.resourceKind == .connector })
        // The plugin's skill comes from its definition, so it can't be missing;
        // the account it needs still blocks.
        #expect(!issues.contains { $0.source == .enabledPackage && $0.resourceKind == .skill })
    }

    /// A follow-up that never named Google Cloud failed at launch with
    /// `capability_runtime_resources_missing` in a workspace where the package
    /// was enabled but not connected, while the task's first turn had passed.
    /// The follow-up said "run" and "line"; the package's `cloud-run` tag and
    /// its skill instructions say them too.
    @Test("an ordinary follow-up does not trip an enabled package that is not connected")
    func ordinaryFollowUpDoesNotTripUnconnectedEnabledPackage() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let package = try #require(PluginCatalog.builtInPackages.first { $0.id == "gcloud-workflow" })

        let workspace = Workspace(name: "GCloud Not Connected", primaryPath: "/tmp/gcloud-not-connected")
        workspace.testEnabledCapabilityIDs = [package.id]
        context.insert(workspace)
        let firstTurn = "Create a file named notes.txt in this workspace containing the single word ok, then reply with done."
        let task = AgentTask(title: "Create a file named notes.txt", goal: firstTurn, workspace: workspace)
        context.insert(task)
        try context.save()

        func launchIssues(_ turn: String) -> [CapabilityRuntimeIntegrityIssue] {
            CapabilityRuntimeIntegrityService.issues(
                for: task,
                packages: [package],
                checkExecutables: false,
                scope: .providerLaunch(contextText: turn)
            )
        }

        #expect(launchIssues(firstTurn).isEmpty)

        let followUp = "Append a second line with the word again to notes.txt in the workspace root, run cat on it, then reply with done."
        let followUpIssues = launchIssues(followUp)
        #expect(followUpIssues.isEmpty, "\(followUpIssues.map(\.message))")

        // A turn that does ask for the package is still stopped.
        #expect(launchIssues("List my BigQuery datasets").contains {
            $0.source == .enabledPackage && $0.resourceKind == .connector
        })
        // "run" alone is ordinary wording, but "Cloud Run" names a service of
        // the package.
        #expect(launchIssues("List Cloud Run services").contains {
            $0.source == .enabledPackage && $0.resourceKind == .connector
        })
    }

    /// The Jira package says it proposes changes "for you to approve".
    @Test("addressing the agent as \"you\" does not trip an enabled package that is not connected")
    func addressingTheAgentDoesNotTripUnconnectedEnabledPackage() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let package = try #require(PluginCatalog.builtInPackages.first { $0.id == "jira-workflow" })

        let workspace = Workspace(name: "Jira Not Connected", primaryPath: "/tmp/jira-not-connected")
        workspace.testEnabledCapabilityIDs = [package.id]
        context.insert(workspace)
        let turn = "Can you rename notes.txt to ideas.txt?"
        let task = AgentTask(title: "Rename a file", goal: turn, workspace: workspace)
        context.insert(task)
        try context.save()

        let issues = CapabilityRuntimeIntegrityService.issues(
            for: task,
            packages: [package],
            checkExecutables: false,
            scope: .providerLaunch(contextText: turn)
        )
        #expect(issues.isEmpty, "\(issues.map(\.message))")
    }

    @Test("package intent reads what a skill is about, not its instructions to the agent")
    func packageIntentIgnoresSkillInstructions() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext

        func package(skillDescription: String, instructions: String) -> PluginPackage {
            PluginPackage(
                id: "runtime-intent-ledger",
                name: "Ledger",
                icon: "book",
                description: "Bookkeeping",
                author: "Tests",
                category: "Tests",
                tags: [],
                version: "1.0.0",
                skills: [PluginSkill(
                    name: "Ledger Agent",
                    icon: "book",
                    description: skillDescription,
                    allowedTools: [],
                    disallowedTools: [],
                    customTools: [],
                    behaviorInstructions: instructions,
                    environmentKeys: [],
                    environmentValues: []
                )],
                connectors: [PluginConnector(
                    name: "Ledger",
                    serviceType: "ledger",
                    icon: "book",
                    description: "Bookkeeping account",
                    baseURL: "https://ledger.example.com",
                    authMethod: "bearer",
                    credentialHints: [.init(key: "LEDGER_TOKEN", hint: "token")],
                    configHints: [],
                    notes: ""
                )],
                localTools: [],
                templates: [],
                governance: .builtInApproved()
            )
        }

        let workspace = Workspace(name: "Ledger Not Connected", primaryPath: "/tmp/ledger-not-connected")
        workspace.testEnabledCapabilityIDs = ["runtime-intent-ledger"]
        context.insert(workspace)
        let turn = "Paint a zebra mural"
        let task = AgentTask(title: "Mural", goal: turn, workspace: workspace)
        context.insert(task)
        try context.save()

        func launchIssues(_ package: PluginPackage) -> [CapabilityRuntimeIntegrityIssue] {
            CapabilityRuntimeIntegrityService.issues(
                for: task,
                packages: [package],
                checkExecutables: false,
                scope: .providerLaunch(contextText: turn)
            )
        }

        let instructionsOnly = launchIssues(package(
            skillDescription: "Reconcile invoices",
            instructions: "Never paint over a zebra crossing. Then reconcile each mural invoice."
        ))
        #expect(instructionsOnly.isEmpty, "\(instructionsOnly.map(\.message))")

        let described = launchIssues(package(
            skillDescription: "Reconcile zebra invoices",
            instructions: "Reconcile each invoice."
        ))
        #expect(described.contains { $0.source == .enabledPackage && $0.resourceKind == .connector })
    }

    @Test("runtime integrity accepts enabled shared Jira when stale local Jira credentials are missing")
    func runtimeIntegrityUsesUsableSharedConnectorOverStaleLocalMatch() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let jiraPackage = try #require(PluginCatalog.builtInPackages.first { $0.id == "jira-workflow" })

        let workspace = Workspace(name: "JSL Jira", primaryPath: "/tmp/jsl-jira")
        workspace.testEnabledCapabilityIDs = [jiraPackage.id]
        context.insert(workspace)

        let jiraSkill = Skill(
            name: "Jira Agent",
            allowedTools: ["Read", "Bash"],
            behaviorInstructions: "Use Jira REST API."
        )
        jiraSkill.isGlobal = true
        context.insert(jiraSkill)

        let staleLocal = Connector(
            name: "Jira",
            serviceType: "jira",
            connectorDescription: "Old local Jira row",
            baseURL: "https://stanfordmed.atlassian.net",
            authMethod: "basic"
        )
        staleLocal.credentialKeys = ["JIRA_EMAIL", "JIRA_API_TOKEN"]
        staleLocal.workspace = workspace
        context.insert(staleLocal)

        let sharedJira = Connector(
            name: "Jira-new",
            serviceType: "jira",
            connectorDescription: "Configured shared Jira",
            baseURL: "https://stanfordmed.atlassian.net",
            authMethod: "basic"
        )
        sharedJira.isGlobal = true
        sharedJira.credentialKeys = ["JIRA_EMAIL", "JIRA_API_TOKEN"]
        workspace.enabledGlobalConnectorIDs = [sharedJira.id.uuidString]
        context.insert(sharedJira)

        let task = AgentTask(
            title: "Use Jira",
            goal: "List Jira tickets",
            workspace: workspace
        )
        context.insert(task)
        try context.save()

        let store = MockSecretStore()
        let sharedEntityID = KeychainSecretStore.connectorEntityID(for: sharedJira.id)
        store.save(key: "JIRA_EMAIL", value: "user@example.com", entityID: sharedEntityID, label: nil)
        store.save(key: "JIRA_API_TOKEN", value: "token", entityID: sharedEntityID, label: nil)

        let issues = CapabilityRuntimeIntegrityService.issues(
            for: task,
            packages: [jiraPackage],
            checkExecutables: false,
            secretStore: store
        )

        #expect(issues.isEmpty)
    }

    @Test("runtime integrity credential issue names the concrete connector row")
    func runtimeIntegrityCredentialIssueNamesConcreteConnector() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let jiraPackage = try #require(PluginCatalog.builtInPackages.first { $0.id == "jira-workflow" })

        let workspace = Workspace(name: "Unreadable Shared Jira", primaryPath: "/tmp/unreadable-shared-jira")
        workspace.testEnabledCapabilityIDs = [jiraPackage.id]
        context.insert(workspace)

        let jiraSkill = Skill(
            name: "Jira Agent",
            allowedTools: ["Read", "Bash"],
            behaviorInstructions: "Use Jira REST API."
        )
        jiraSkill.isGlobal = true
        context.insert(jiraSkill)

        let sharedJira = Connector(
            name: "Jira-new",
            serviceType: "jira",
            connectorDescription: "Configured shared Jira",
            baseURL: "https://stanfordmed.atlassian.net",
            authMethod: "basic"
        )
        sharedJira.isGlobal = true
        sharedJira.credentialKeys = ["JIRA_EMAIL", "JIRA_API_TOKEN"]
        workspace.enabledGlobalConnectorIDs = [sharedJira.id.uuidString]
        context.insert(sharedJira)

        let task = AgentTask(
            title: "Use Jira",
            goal: "List Jira tickets",
            workspace: workspace
        )
        context.insert(task)
        try context.save()

        let issues = CapabilityRuntimeIntegrityService.issues(
            for: task,
            packages: [jiraPackage],
            checkExecutables: false,
            secretStore: MockSecretStore()
        )

        let issue = try #require(issues.first { $0.resourceKind == .credential })
        #expect(issue.resourceName == "Jira-new")
        #expect(issue.message == "connector Jira-new is missing Keychain value: JIRA_EMAIL, JIRA_API_TOKEN")
    }

    @Test("runtime integrity normalizes connector credential gaps in diagnostics")
    func runtimeIntegrityNormalizesConnectorCredentialGapsInDiagnostics() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let jiraPackage = try #require(PluginCatalog.builtInPackages.first { $0.id == "jira-workflow" })

        let workspace = Workspace(name: "Padded Shared Jira", primaryPath: "/tmp/padded-shared-jira")
        workspace.testEnabledCapabilityIDs = [jiraPackage.id]
        context.insert(workspace)

        let jiraSkill = Skill(
            name: "Jira Agent",
            allowedTools: ["Read", "Bash"],
            behaviorInstructions: "Use Jira REST API."
        )
        jiraSkill.isGlobal = true
        context.insert(jiraSkill)

        let sharedJira = Connector(
            name: "Jira-new",
            serviceType: "jira",
            connectorDescription: "Configured shared Jira",
            baseURL: "https://stanfordmed.atlassian.net",
            authMethod: "basic"
        )
        sharedJira.isGlobal = true
        sharedJira.credentialKeys = [" JIRA_EMAIL ", "  ", "\nJIRA_API_TOKEN\t"]
        workspace.enabledGlobalConnectorIDs = [sharedJira.id.uuidString]
        context.insert(sharedJira)

        let task = AgentTask(
            title: "Use Jira",
            goal: "List Jira tickets",
            workspace: workspace
        )
        context.insert(task)
        try context.save()

        let issues = CapabilityRuntimeIntegrityService.issues(
            for: task,
            packages: [jiraPackage],
            checkExecutables: false,
            secretStore: MockSecretStore()
        )

        let issue = try #require(issues.first { $0.resourceKind == .credential })
        #expect(issue.resourceName == "Jira-new")
        #expect(issue.message == "connector Jira-new is missing Keychain value: JIRA_EMAIL, JIRA_API_TOKEN")
    }

    @Test("provider launch audit separates configured and scoped capabilities")
    func providerLaunchAuditSeparatesConfiguredAndScopedCapabilities() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Audit Scope", primaryPath: "/tmp/audit-scope")
        context.insert(workspace)

        let mailSkill = Skill(
            name: "Stanford Graph Mail Agent",
            skillDescription: "Read Stanford email through Microsoft Graph",
            allowedTools: ["Read", "Bash"],
            behaviorInstructions: "Use the mail bridge."
        )
        mailSkill.workspace = workspace
        context.insert(mailSkill)

        let task = AgentTask(
            title: "Create a JavaScript page",
            goal: "create a standalone HTML and JavaScript page",
            workspace: workspace
        )
        task.skills = [mailSkill]
        context.insert(task)
        try context.save()

        let fields = CapabilityAudit.taskContextFields(
            source: "test",
            task: task,
            scope: .providerLaunch(contextText: task.goal)
        )

        #expect(fields["capability_scope"] == "provider_launch")
        #expect(fields["scope_pruned"] == "true")
        #expect(fields["configured_skill_count"] == "1")
        #expect(fields["resolved_skill_count"] == "0")
        #expect(fields["configured_skill_names"] == "Stanford Graph Mail Agent")
        #expect(fields["scope_excluded_skill_names"] == "Stanford Graph Mail Agent")
    }

    @Test("enabled package denied by catalog policy blocks runtime activation")
    func enabledPackageDeniedByCatalogPolicyBlocksRuntimeActivation() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Runtime Policy", primaryPath: "/tmp/runtime-policy")
        let package = PluginPackage(
            id: "runtime-draft",
            name: "Runtime Draft",
            icon: "puzzlepiece.extension",
            description: "Draft package",
            author: "Tests",
            category: "Tests",
            tags: [],
            version: "1.0.0",
            skills: [],
            connectors: [],
            localTools: [],
            templates: [],
            governance: .localDraft()
        )
        workspace.testEnabledCapabilityIDs = [package.id]
        context.insert(workspace)
        let task = AgentTask(title: "Use draft", goal: "Run draft capability", workspace: workspace)
        context.insert(task)
        try context.save()

        let issues = CapabilityRuntimeIntegrityService.issues(
            for: task,
            packages: [package],
            checkExecutables: false,
            policyContext: CapabilityCatalogPolicyContext.workspaceUser(
                workspace: workspace,
                currentAppVersion: SemanticVersion(1, 0, 0)
            )
        )

        #expect(issues.map(\.resourceKind) == [.policy])
        #expect(issues.first?.message.contains("catalog policy blocks runtime activation") == true)
    }

    @Test("pack-disabled enabled package does not block runtime activation")
    func packDisabledEnabledPackageDoesNotBlockRuntimeActivation() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let package = PluginPackage(
            id: "runtime-pack-disabled",
            name: "Runtime Pack Disabled",
            icon: "puzzlepiece.extension",
            description: "Disabled by pack policy",
            author: "Tests",
            category: "Tests",
            tags: [],
            version: "1.0.0",
            skills: [PluginSkill(
                name: "Missing Pack Skill",
                icon: "puzzlepiece.extension",
                description: "Missing skill",
                allowedTools: ["Read"],
                disallowedTools: [],
                customTools: [],
                behaviorInstructions: "Read carefully.",
                environmentKeys: [],
                environmentValues: []
            )],
            connectors: [],
            localTools: [],
            templates: [],
            governance: .builtInApproved()
        )
        let workspace = Workspace(name: "Runtime Pack Policy", primaryPath: "/tmp/runtime-pack-policy")
        workspace.testEnabledCapabilityIDs = [package.id]
        workspace.enabledPackIDs = ["astra.pack.policy-test"]
        context.insert(workspace)
        let task = AgentTask(title: "Use disabled package", goal: "Run disabled capability", workspace: workspace)
        context.insert(task)
        try context.save()
        let packPolicy = runtimePackPolicy(restrictions: [
            AstraPackPolicyRestriction(
                id: "disable-runtime",
                contributionKind: "capabilityPackage",
                action: "disableCapability",
                effect: "restrict",
                targetID: package.id
            )
        ])

        let issues = CapabilityRuntimeIntegrityService.issues(
            for: task,
            packages: [package],
            checkExecutables: false,
            policyContext: CapabilityCatalogPolicyContext.currentUser(
                workspace: workspace,
                approvalRecords: [],
                packPolicy: packPolicy
            )
        )

        #expect(issues.isEmpty)
    }

    @Test("pack review-gated enabled package reports policy issue")
    func packReviewGatedEnabledPackageReportsPolicyIssue() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let package = PluginPackage(
            id: "runtime-pack-review",
            name: "Runtime Pack Review",
            icon: "puzzlepiece.extension",
            description: "Review gated by pack policy",
            author: "Tests",
            category: "Tests",
            tags: [],
            version: "1.0.0",
            skills: [],
            connectors: [],
            localTools: [],
            templates: [],
            governance: .builtInApproved()
        )
        let workspace = Workspace(name: "Runtime Pack Review", primaryPath: "/tmp/runtime-pack-review")
        workspace.testEnabledCapabilityIDs = [package.id]
        context.insert(workspace)
        let task = AgentTask(title: "Use review-gated package", goal: "Run review-gated capability", workspace: workspace)
        context.insert(task)
        try context.save()
        let packPolicy = runtimePackPolicy(restrictions: [
            AstraPackPolicyRestriction(
                id: "review-runtime",
                contributionKind: "capabilityPackage",
                action: "requireReviewGate",
                effect: "restrict",
                targetID: package.id,
                message: "Runtime pack review is required."
            )
        ])

        let issues = CapabilityRuntimeIntegrityService.issues(
            for: task,
            packages: [package],
            checkExecutables: false,
            policyContext: CapabilityCatalogPolicyContext.currentUser(
                workspace: workspace,
                approvalRecords: [],
                packPolicy: packPolicy
            )
        )

        #expect(issues.map(\.resourceKind) == [.policy])
        #expect(issues.first?.message.contains("Runtime pack review is required") == true)
    }

    @Test("enabled package with unauthenticated prerequisite blocks runtime activation")
    func enabledPackageWithUnauthenticatedPrerequisiteBlocksRuntimeActivation() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let prerequisite = CommonCLIPrerequisites.githubAuth
        let package = PluginPackage(
            id: "runtime-auth-prereq",
            name: "Runtime Auth Prereq",
            icon: "terminal",
            description: "Package requiring CLI auth",
            author: "Tests",
            category: "Tests",
            tags: [],
            version: "1.0.0",
            skills: [],
            connectors: [],
            localTools: [],
            templates: [],
            prerequisites: [prerequisite],
            governance: .builtInApproved()
        )
        let workspace = Workspace(name: "Runtime Auth", primaryPath: "/tmp/runtime-auth")
        workspace.testEnabledCapabilityIDs = [package.id]
        context.insert(workspace)
        let task = AgentTask(title: "Use auth package", goal: "Use GitHub", workspace: workspace)
        context.insert(task)
        try context.save()

        let issues = CapabilityRuntimeIntegrityService.issues(
            for: task,
            packages: [package],
            checkExecutables: false,
            prerequisiteStatuses: [prerequisite.id: .unauthenticated(detail: "not logged in")]
        )

        #expect(issues.map(\.resourceKind) == [.credential])
        #expect(issues.first?.resourceName == "GitHub repository access")
        #expect(issues.first?.message.contains("Run `gh auth login`.") == true)
    }

    /// Prod task 7900335C: a cold `gcloud --version` outlasted its 3s probe and
    /// failed the launch with `capability_runtime_resources_missing`, telling a
    /// signed-in user to run `gcloud auth login`.
    @Test("Google Cloud probes that get no answer do not block launch; a signed-out account still does")
    func gcloudProbeTimeoutDoesNotBlockButSignedOutAccountDoes() async throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let package = PluginPackage(
            id: "runtime-gcloud-prereq",
            name: "Google Cloud",
            icon: "cloud",
            description: "Package requiring gcloud",
            author: "Tests",
            category: "Tests",
            tags: [],
            version: "1.0.0",
            skills: [],
            connectors: [],
            localTools: [],
            templates: [],
            prerequisites: [CommonCLIPrerequisites.gcloud, CommonCLIPrerequisites.gcloudAuth],
            governance: .builtInApproved()
        )
        let workspace = Workspace(name: "Runtime GCloud", primaryPath: "/tmp/runtime-gcloud")
        workspace.testEnabledCapabilityIDs = [package.id]
        context.insert(workspace)
        let task = AgentTask(title: "Use gcloud package", goal: "Query BigQuery", workspace: workspace)
        context.insert(task)
        try context.save()

        func launchIssues(authList: RunResult) async -> [CapabilityRuntimeIntegrityIssue] {
            let runner = StubBinaryRunner()
            await runner.setResponse(
                forKey: "/usr/bin/env which gcloud",
                result: RunResult(outcome: .exited(code: 0), stdout: "/opt/homebrew/bin/gcloud\n", stderr: "")
            )
            await runner.setResponse(
                forKey: "/opt/homebrew/bin/gcloud --version",
                result: RunResult(outcome: .timedOut, stdout: "", stderr: "")
            )
            await runner.setResponse(
                forKey: "/opt/homebrew/bin/gcloud config config-helper --format=value(credential.token_expiry)",
                result: authList
            )
            let statuses = await CapabilityHealthService.prerequisiteStatuses(
                for: package,
                cache: PreflightCache(checker: EnvironmentHealthChecker(runner: runner))
            )
            return CapabilityRuntimeIntegrityService.issues(
                for: task,
                packages: [package],
                checkExecutables: false,
                prerequisiteStatuses: statuses
            )
        }

        let silent = await launchIssues(authList: RunResult(outcome: .timedOut, stdout: "", stderr: ""))
        #expect(silent.isEmpty, "No answer is not evidence of a broken or signed-out gcloud: \(silent.map(\.message))")

        let signedOut = await launchIssues(authList: RunResult(outcome: .exited(code: 0), stdout: "\n", stderr: ""))
        #expect(signedOut.map(\.resourceKind) == [.credential])
        #expect(signedOut.first?.resourceName == "Google Cloud login")
        #expect(signedOut.first?.message.contains("Run `gcloud auth login` to sign in.") == true)
    }

    @Test("inactive matching local tool reports active workspace wording")
    func inactiveMatchingLocalToolReportsActiveWorkspaceWording() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let package = PluginPackage(
            id: "runtime-local-tool",
            name: "Runtime Local Tool",
            icon: "terminal",
            description: "Package requiring a local tool",
            author: "Tests",
            category: "Tests",
            tags: [],
            version: "1.0.0",
            skills: [],
            connectors: [],
            localTools: [
                PluginLocalTool(
                    name: "Shared Helper",
                    description: "Shared helper",
                    icon: "terminal",
                    toolType: "cli",
                    command: "shared-helper",
                    arguments: ""
                )
            ],
            templates: [],
            governance: .builtInApproved()
        )
        let workspace = Workspace(name: "Runtime Local Tool", primaryPath: "/tmp/runtime-local-tool")
        workspace.testEnabledCapabilityIDs = [package.id]
        context.insert(workspace)

        let globalTool = LocalTool(name: "Shared Helper", toolType: "cli", command: "shared-helper")
        globalTool.isGlobal = true
        context.insert(globalTool)

        let task = AgentTask(title: "Use local tool", goal: "Use shared helper", workspace: workspace)
        context.insert(task)
        try context.save()

        let issues = CapabilityRuntimeIntegrityService.issues(
            for: task,
            packages: [package],
            checkExecutables: false
        )

        #expect(issues.map(\.resourceKind) == [.localTool])
        #expect(issues.first?.resourceName == "Shared Helper")
        #expect(issues.first?.message == "local tool Shared Helper is not active for this workspace")
    }

    @Test("runtime integrity validates matched local tool executable")
    func runtimeIntegrityValidatesMatchedLocalToolExecutable() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let packageCommand = "astra-missing-helper-\(UUID().uuidString)"
        let package = PluginPackage(
            id: "runtime-local-tool-executable",
            name: "Runtime Local Tool Executable",
            icon: "terminal",
            description: "Package requiring a local tool",
            author: "Tests",
            category: "Tests",
            tags: [],
            version: "1.0.0",
            skills: [],
            connectors: [],
            localTools: [
                PluginLocalTool(
                    name: "Shared Helper",
                    description: "Shared helper",
                    icon: "terminal",
                    toolType: "cli",
                    command: packageCommand,
                    arguments: ""
                )
            ],
            templates: [],
            governance: .builtInApproved()
        )
        let workspace = Workspace(name: "Runtime Local Tool Executable", primaryPath: "/tmp/runtime-local-tool-executable")
        workspace.testEnabledCapabilityIDs = [package.id]
        context.insert(workspace)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CapabilityRuntimeIntegrityServiceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("shared-helper")
        try "#!/bin/sh\nexit 0\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let configuredTool = LocalTool(name: "Shared Helper", toolType: "cli", command: executable.path)
        configuredTool.workspace = workspace
        context.insert(configuredTool)

        let task = AgentTask(title: "Use local tool", goal: "Use shared helper", workspace: workspace)
        context.insert(task)
        try context.save()

        let issues = CapabilityRuntimeIntegrityService.issues(
            for: task,
            packages: [package],
            checkExecutables: true
        )

        #expect(issues.isEmpty)
    }

    @Test("unknown browser adapter IDs are runtime integrity issues")
    func unknownBrowserAdapterIDsAreRuntimeIntegrityIssues() throws {
        let container = try makeRuntimeIntegrityContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Unknown Adapter", primaryPath: "/tmp/runtime-unknown-adapter")
        let package = PluginPackage(
            id: "unknown-browser-package",
            name: "Unknown Browser Package",
            icon: "safari",
            description: "Unknown browser adapter",
            author: "Tests",
            category: "Browser",
            tags: [],
            version: "1.0.0",
            skills: [],
            connectors: [],
            localTools: [],
            templates: [],
            browserAdapters: ["unknownAdapter"],
            governance: .builtInApproved(riskLevel: .high)
        )
        workspace.testEnabledCapabilityIDs = [package.id]
        context.insert(workspace)
        let task = AgentTask(title: "Use browser", goal: "Use unknown adapter", workspace: workspace)
        context.insert(task)
        try context.save()

        let issues = CapabilityRuntimeIntegrityService.issues(
            for: task,
            packages: [package],
            checkExecutables: false
        )

        #expect(issues.map(\.resourceKind) == [.browserAdapter])
        #expect(issues.first?.resourceName == "unknownAdapter")
        #expect(issues.first?.message.contains("not known to ASTRA") == true)
    }

    private func runtimePackPolicy(restrictions: [AstraPackPolicyRestriction]) -> PackResolvedPolicy {
        AstraPackPolicyResolver.resolve(
            composition: AstraPackComposition.resolve(packs: [
                AstraPackManifest(
                    formatVersion: 1,
                    id: "astra.pack.policy-test",
                    name: "Policy Test",
                    version: "1.0.0",
                    coreAPIVersion: "1.0",
                    description: "Policy test pack.",
                    policyRestrictions: restrictions
                )
            ])
        )
    }
}
