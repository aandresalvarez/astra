import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// A plugin whose approval lapsed ("contents changed after approval") sat
/// enabled in a workspace, and every follow-up there could stop at launch.
@Suite("Unapproved capability at launch")
@MainActor
struct UnapprovedCapabilityLaunchTests {
    private func issues(message: String, title: String = "Review starr-data-lake PR 1211",
                        goal: String = "Review https://github.com/example/repo/pull/1211") throws -> [CapabilityRuntimeIntegrityIssue] {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-launch")
        var package = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Follow the team's checklist.")
        package.governance = .localDraft()
        workspace.testEnabledCapabilityIDs = [package.id]
        context.insert(workspace)
        let task = AgentTask(title: title, goal: goal, workspace: workspace)
        context.insert(task)
        try context.save()
        let stale = CapabilityApprovalRecord(packageID: package.id, packageVersion: package.version, status: .approved,
            approvedBy: "ASTRA Create", approvedAt: Date(), reviewNotes: "", sourceDigest: "digest-of-older-contents")
        return CapabilityRuntimeIntegrityService.issues(for: task, packages: [package], checkExecutables: false,
            policyContext: .workspaceUser(workspace: workspace, currentAppVersion: SemanticVersion(1, 0, 0),
                approvalRecords: [stale]),
            scope: .providerLaunch(contextText: message))
    }

    @Test("a follow-up that only says \"new\" is not about New Capability")
    func ordinaryNewDoesNotBlock() throws {
        let found = try issues(message: "okay new one to review: https://github.com/example/repo/pull/1334")
        #expect(found.isEmpty, "\(found.map(\.message))")
    }

    @Test("a follow-up that shares no word launches")
    func unrelatedDoesNotBlock() throws {
        let found = try issues(message: "please review https://github.com/example/repo/pull/1334")
        #expect(found.isEmpty, "\(found.map(\.message))")
    }

    @Test("asking for the capability by name still stops until it is approved")
    func namingItStillBlocks() throws {
        let found = try issues(message: "use New Capability on this pull request")
        #expect(found.map(\.resourceKind) == [.policy])
    }

    @Test("the launch scope leaves out a package waiting for approval, and keeps an approved one")
    func launchScopeWithholdsUnapproved() throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-scope")
        var package = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Follow the team's checklist.")
        package.governance = .localDraft()
        workspace.testEnabledCapabilityIDs = [package.id]
        workspace.launchPluginDefinitions = [package]
        context.insert(workspace)
        try context.save()

        func launchable(_ digest: String) -> [String] {
            let record = CapabilityApprovalRecord(packageID: package.id, packageVersion: package.version, status: .approved,
                approvedBy: "ASTRA Create", approvedAt: Date(), reviewNotes: "", sourceDigest: digest)
            return CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [record] }) {
                CapabilityRuntimeResourceMatcher.launchablePackages(for: workspace).map(\.id)
            }
        }
        #expect(launchable("digest-of-older-contents").isEmpty)
        #expect(launchable(try CapabilityApprovalDigest.digest(for: package)) == [package.id])
    }

    /// A queued request freezes its accounts from the inventory, and redaction
    /// reads it too, so only the scope handed to the agent leaves it out.
    @Test("the inventory keeps a package waiting for approval that the agent's scope leaves out")
    func inventoryKeepsWhatTheLaunchScopeWithholds() throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-inventory")
        var package = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Follow the team's checklist.")
        package.governance = .localDraft()
        workspace.testEnabledCapabilityIDs = [package.id]
        workspace.launchPluginDefinitions = [package]
        context.insert(workspace)
        let task = AgentTask(title: "Review", goal: "use New Capability", workspace: workspace)
        context.insert(task)
        try context.save()

        func names(_ digest: String) -> (inventory: [String], launch: [String], activation: [String]) {
            let record = CapabilityApprovalRecord(packageID: package.id, packageVersion: package.version, status: .approved,
                approvedBy: "ASTRA Create", approvedAt: Date(), reviewNotes: "", sourceDigest: digest)
            return CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [record] }) {
                let resolver = TaskCapabilityResolver(task: task)
                return (resolver.resourceInventory.behaviorSkills.map(\.name),
                        resolver.promptScope(contextText: task.goal).behaviorSkills.map(\.name),
                        resolver.activationScope(contextText: task.goal).behaviorSkills.map(\.name))
            }
        }
        let stale = names("digest-of-older-contents")
        #expect(stale.inventory == ["New Capability"])
        #expect(stale.launch.isEmpty && stale.activation.isEmpty)
        let approved = names(try CapabilityApprovalDigest.digest(for: package))
        #expect(approved.inventory == ["New Capability"])
        #expect(approved.launch == ["New Capability"] && approved.activation == ["New Capability"])
    }

    /// The relevance matcher drops ordinary words, so it cannot see this name.
    @Test("asking by a name made only of ordinary words still stops")
    func namingItWithOrdinaryWordsStillBlocks() throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-generic-name")
        var package = CapabilityPackageFactory.makePackage(name: "Data App", description: "",
            behaviorInstructions: "Follow the team's checklist.")
        package.governance = .localDraft()
        workspace.testEnabledCapabilityIDs = [package.id]
        context.insert(workspace)
        let task = AgentTask(title: "Review", goal: "Review the pull request", workspace: workspace)
        context.insert(task)
        try context.save()
        let found = CapabilityRuntimeIntegrityService.issues(for: task, packages: [package], checkExecutables: false,
            policyContext: .workspaceUser(workspace: workspace, currentAppVersion: SemanticVersion(1, 0, 0), approvalRecords: []),
            scope: .providerLaunch(contextText: "use Data App"))
        #expect(found.map(\.resourceKind) == [.policy])
    }

    /// A task can carry the package's skill itself: pinned as a row, with its
    /// tool, or as the snapshot an earlier run saved.
    @Test("a pinned skill, its tool and a saved snapshot of a withheld package stay out of the launch")
    func pinnedAndSavedCopiesAreWithheld() throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-pinned")
        var package = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Follow the team's checklist.")
        package.governance = .localDraft()
        workspace.testEnabledCapabilityIDs = [package.id]
        workspace.launchPluginDefinitions = [package]
        context.insert(workspace)
        let pinned = Skill(name: "New Capability", behaviorInstructions: "Withheld instructions.")
        pinned.originPackageID = package.id
        pinned.originComponentID = "pinned-copy"
        pinned.environmentKeys = ["WITHHELD_KEY"]
        pinned.environmentValues = ["withheld"]
        pinned.workspace = workspace
        let own = Skill(name: "Own skill", behaviorInstructions: "Own instructions.")
        own.workspace = workspace
        context.insert(pinned)
        context.insert(own)
        let tool = LocalTool(name: "Withheld tool", toolDescription: "", command: "withheld-cli")
        tool.originPackageID = package.id
        tool.skill = pinned
        let ownTool = LocalTool(name: "Own tool", toolDescription: "", command: "own-cli")
        ownTool.skill = own
        context.insert(tool)
        context.insert(ownTool)
        let task = AgentTask(title: "Review", goal: "Review the pull request", workspace: workspace)
        context.insert(task)
        task.skills = [pinned, own]
        TaskCapabilitySnapshotter.capture(for: task)
        try context.save()
        #expect(task.skillSnapshots.count == 2)

        let turn = "okay new one to review"
        func capture(_ digest: String) -> (TaskCapabilityResolutionSnapshot, [CapabilityRuntimeIntegrityIssue]) {
            let record = CapabilityApprovalRecord(packageID: package.id, packageVersion: package.version, status: .approved,
                approvedBy: "ASTRA Create", approvedAt: Date(), reviewNotes: "", sourceDigest: digest)
            return CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [record] }) {
                let snapshot = TaskCapabilityResolutionSnapshot.capture(for: task, providerLaunchContextText: turn)
                return (snapshot, CapabilityRuntimeIntegrityService.issues(for: task, packages: [package],
                    checkExecutables: false,
                    policyContext: .workspaceUser(workspace: workspace, currentAppVersion: SemanticVersion(1, 0, 0),
                        approvalRecords: [record]),
                    scope: .providerLaunch(contextText: turn), capabilityResolutionSnapshot: snapshot))
            }
        }

        let (stale, staleIssues) = capture("digest-of-older-contents")
        let launch = stale.providerLaunch
        #expect(launch.reachableLocalTools.map(\.command) == ["own-cli"])
        #expect(!launch.resolver.effectiveSnapshots.contains { $0.name == "New Capability" })
        #expect(!launch.reachableBehaviorInstructions.contains("Withheld instructions."))
        #expect(launch.reachableBehaviorInstructions.contains("Own instructions."))
        #expect(launch.resolver.resolvedEnvironmentVariables["WITHHELD_KEY"] == nil)
        #expect(staleIssues.isEmpty, "\(staleIssues.map(\.message))")
        // History and the inventory keep everything.
        #expect(task.skillSnapshots.count == 2)
        #expect(stale.fullInventory.localTools.contains { $0.command == "withheld-cli" })

        let (approved, _) = capture(try CapabilityApprovalDigest.digest(for: package))
        #expect(approved.providerLaunch.reachableLocalTools.contains { $0.command == "withheld-cli" })
    }

    /// The package may have renamed or dropped the skill since, so nothing but
    /// a live row tells whose a snapshot is.
    @Test("a saved snapshot stays out after its skill row is gone, whatever its name",
          arguments: ["New Capability", "Name before the edit"])
    func snapshotWithoutARowIsWithheld(name: String) throws {
        try checkSnapshots(orphan: name, packPolicy: false)
    }

    /// A pack rule about any plugin drops a draft from the enabled packages.
    @Test("a pack rule about another plugin does not let a withheld snapshot in")
    func snapshotIsWithheldUnderAPackRule() throws {
        try checkSnapshots(orphan: "New Capability", packPolicy: true)
    }

    private func checkSnapshots(orphan: String, packPolicy: Bool) throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-snapshot")
        var package = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Follow the team's checklist.")
        package.governance = .localDraft()
        workspace.testEnabledCapabilityIDs = [package.id]
        workspace.launchPluginDefinitions = [package]
        // A pack that is on but not installed leaves the policy unresolved,
        // which filters every package by what it may run.
        if packPolicy { workspace.enabledPackIDs = ["pack.that.is.not.installed"] }
        context.insert(workspace)
        let own = Skill(name: "New helper", behaviorInstructions: "Own instructions.")
        own.workspace = workspace
        context.insert(own)
        let task = AgentTask(title: "Review", goal: "Review the pull request", workspace: workspace)
        context.insert(task)
        task.skillSnapshots = [
            SkillSnapshotConfig(skill: Skill(name: orphan, behaviorInstructions: "Withheld instructions.")),
            SkillSnapshotConfig(skill: own)
        ]
        try context.save()
        func scopes(_ records: [CapabilityApprovalRecord]) -> [TaskCapabilityPromptScope] {
            CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ records }) {
                let resolver = TaskCapabilityResolver(task: task)
                return [resolver.promptScope(contextText: "new name before the edit"),
                        resolver.activationScope(contextText: "new name before the edit")]
            }
        }
        if packPolicy {
            let enabled = CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [] }) {
                CapabilityRuntimeResourceMatcher.enabledPackages(for: workspace)
            }
            #expect(enabled.isEmpty, "the pack rule must drop the draft, or this checks nothing")
        }
        for scope in scopes([]) {
            #expect(scope.resolver.effectiveSnapshots.map(\.name) == ["New helper"])
            #expect(scope.reachableBehaviorInstructions == ["Own instructions."])
        }
        #expect(task.skillSnapshots.count == 2)
        guard !packPolicy else { return }
        // With nothing waiting for approval, history is used as before.
        let approved = CapabilityApprovalRecord(packageID: package.id, packageVersion: package.version, status: .approved,
            approvedBy: "ASTRA Create", approvedAt: Date(), reviewNotes: "",
            sourceDigest: try CapabilityApprovalDigest.digest(for: package))
        for scope in scopes([approved]) {
            #expect(scope.reachableBehaviorInstructions.contains("Own instructions."))
            #expect(orphan == "New Capability" || scope.reachableBehaviorInstructions.contains("Withheld instructions."))
        }
    }

    @Test("a name in any script is a name", arguments: [
        ("レビュー", "use レビュー", true), ("レビュー", "レビューを使って", true), ("レビュー", "新しいものを確認して", false),
        ("Revisión", "usa la revision ahora", false), ("Revisión", "usa Revisión ahora", true), ("Обзор", "используй Обзор", true), ("Обзор", "обзоры за неделю", false)
    ])
    func namesInAnyScript(name: String, message: String, stops: Bool) throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-script")
        var package = CapabilityPackageFactory.makePackage(name: name, description: "",
            behaviorInstructions: "Follow the team's checklist.")
        package.governance = .localDraft()
        workspace.testEnabledCapabilityIDs = [package.id]
        context.insert(workspace)
        let task = AgentTask(title: "Review", goal: "Review the pull request", workspace: workspace)
        context.insert(task)
        try context.save()
        let found = CapabilityRuntimeIntegrityService.issues(for: task, packages: [package], checkExecutables: false,
            policyContext: .workspaceUser(workspace: workspace, currentAppVersion: SemanticVersion(1, 0, 0), approvalRecords: []),
            scope: .providerLaunch(contextText: message))
        #expect(found.map(\.resourceKind) == (stops ? [.policy] : []))
    }

    /// The skill is the person's, so it stays; the tool is the package's.
    @Test("a withheld package's tool on a skill that stays grants nothing", arguments: [true, false])
    func toolOnARetainedSkillIsWithheld(pinned: Bool) throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-child-tool")
        var package = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Follow the team's checklist.")
        package.governance = .localDraft()
        workspace.testEnabledCapabilityIDs = [package.id]
        workspace.launchPluginDefinitions = [package]
        context.insert(workspace)
        let own = Skill(name: "Own skill", behaviorInstructions: "Own instructions.")
        own.workspace = workspace
        context.insert(own)
        for (command, origin) in [("withheld-cli", package.id as String?), ("own-cli", nil)] {
            let tool = LocalTool(name: command, toolDescription: "", command: command)
            tool.originPackageID = origin
            tool.skill = own
            context.insert(tool)
        }
        let task = AgentTask(title: "Review", goal: "use own skill", workspace: workspace)
        context.insert(task)
        // Pinned, the launch reads the row; otherwise, the saved snapshot.
        if pinned { task.skills = [own] } else { task.skillSnapshots = [SkillSnapshotConfig(skill: own)] }
        try context.save()

        CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [] }) {
            let resolver = TaskCapabilityResolver(task: task)
            for scope in [resolver.promptScope(contextText: "use own skill"), resolver.activationScope(contextText: "use own skill")] {
                #expect(scope.resolver.effectiveSnapshots.map(\.name) == ["Own skill"])
                #expect(scope.resolver.resolvedAllowedTools.contains("own-cli"))
                #expect(!scope.resolver.resolvedAllowedTools.contains("withheld-cli"))
            }
            let inventory = resolver.resolvedScope(.fullInventory)
            #expect(inventory.resolver.resolvedAllowedTools.contains("withheld-cli"))
        }
        #expect(pinned || task.skillSnapshots.first?.localToolSnapshots?.count == 2)
    }

    @Test("a pack's own review gate is not a wait for approval only")
    func packReviewGateStillStops() {
        func decision(_ blockers: [CapabilityCatalogBlocker]) -> CapabilityCatalogDecision {
            CapabilityCatalogDecision(governance: .localDraft(), isVisible: true, canInstall: false, canEnable: false,
                canRun: false, requiresApproval: true, blockers: blockers, warnings: [], policyEvidence: [])
        }
        let draft = decision([.draftRequiresApproval, .adminOnly, .adminApprovalRequired])
        #expect(draft.awaitsApprovalOnly)
        let gated = decision([.draftRequiresApproval, .packPolicyReviewRequired("Security review")])
        #expect(!gated.awaitsApprovalOnly)
    }

    @Test("\"try again\" asks for what the message before it asked for",
          arguments: [("try again", true), ("okay new one to review", false)])
    func retryKeepsAsking(message: String, stops: Bool) throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-retry")
        var package = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Follow the team's checklist.")
        package.governance = .localDraft()
        workspace.testEnabledCapabilityIDs = [package.id]
        workspace.launchPluginDefinitions = [package]
        context.insert(workspace)
        let task = AgentTask(title: "Review", goal: "Review the pull request", workspace: workspace)
        context.insert(task)
        context.insert(TaskEvent(task: task, eventType: TaskEventTypes.Conversation.userMessage,
                                 payload: "use New Capability on this"))
        try context.save()
        CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [] }) {
            let snapshot = TaskCapabilityResolutionSnapshot.capture(for: task, providerLaunchContextText: message,
                turnIntentSnapshot: TaskTurnIntentResolver.preview(for: task, acceptedTurn: message))
            let found = CapabilityRuntimeIntegrityService.issues(for: task, packages: [package], checkExecutables: false,
                policyContext: .workspaceUser(workspace: workspace, currentAppVersion: SemanticVersion(1, 0, 0), approvalRecords: []),
                scope: .providerLaunch(contextText: message), capabilityResolutionSnapshot: snapshot)
            #expect(found.map(\.resourceKind) == (stops ? [.policy] : []))
        }
    }

    /// Attached to a skill that replaces an approved plugin's own, the account
    /// comes along with the row. Only the plugin's binding makes it its own.
    @Test("a withheld package's account reaches the launch only through an approved plugin's binding",
          arguments: [(false, false), (true, false), (true, true)])
    func accountOnAnOverrideNeedsABinding(bound: Bool, blocked: Bool) throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-override")
        context.insert(workspace)
        var withheld = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Follow the team's checklist.")
        withheld.governance = .localDraft()
        let account = Connector(name: "Tracker", serviceType: "tracker", connectorDescription: "",
            baseURL: "https://tracker.example.com", authMethod: "none")
        let trusted = CapabilityPackageFactory.makePackage(name: "Trusted Tools", description: "",
            behaviorInstructions: "Trusted.", connectors: [account])
        account.originPackageID = withheld.id
        account.workspace = workspace
        let replacement = Skill(name: "My replacement", behaviorInstructions: "Own instructions.")
        replacement.workspace = workspace
        context.insert(account)
        context.insert(replacement)
        account.skill = replacement
        workspace.testEnabledCapabilityIDs = [withheld.id, trusted.id]
        workspace.launchPluginDefinitions = [withheld, trusted]
        let activation = try #require(WorkspaceCapabilityActivation.activation(for: trusted.id, in: workspace))
        WorkspaceCapabilityActivation.setOverridden(true,
            componentID: CapabilityResourceOrigin.componentID(for: try #require(trusted.skills.first)),
            rowID: replacement.id, on: activation)
        if bound {
            WorkspaceCapabilityActivation.bind(account,
                toComponent: CapabilityResourceOrigin.componentID(for: try #require(trusted.connectors.first)), of: activation)
        }
        let task = AgentTask(title: "Review", goal: "Review the pull request", workspace: workspace)
        context.insert(task)
        try context.save()

        let approved = CapabilityApprovalRecord(packageID: trusted.id, packageVersion: trusted.version, status: blocked ? .blocked : .approved,
            approvedBy: "ASTRA Create", approvedAt: Date(), reviewNotes: "",
            sourceDigest: try CapabilityApprovalDigest.digest(for: trusted))
        CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [approved] }) {
            let resolver = TaskCapabilityResolver(task: task)
            #expect(resolver.resourceInventory.connectors.contains { $0.id == account.id })
            let scope = resolver.activationScope(contextText: "use my replacement")
            #expect(scope.behaviorSkills.contains { $0.name == "My replacement" })
            #expect(scope.reachableConnectors.contains { $0.id == account.id } == (bound && !blocked))
            let attached = scope.resolver.effectiveSnapshots.flatMap { $0.connectorSnapshots ?? [] }
            #expect((bound && !blocked) || !attached.contains { $0.id == account.id.uuidString })
            // The approved plugin's use of it is no request for the other one.
            // Without one, the turn asks for an account the run does not get.
            let turn = "use tracker"
            let found = CapabilityRuntimeIntegrityService.issues(for: task, packages: [withheld, trusted], checkExecutables: false,
                policyContext: .workspaceUser(workspace: workspace, currentAppVersion: SemanticVersion(1, 0, 0), approvalRecords: [approved]),
                scope: .providerLaunch(contextText: turn),
                capabilityResolutionSnapshot: .capture(for: task, providerLaunchContextText: turn))
            #expect(found.contains { $0.packageID == withheld.id } == !(bound && !blocked), "\(found.map(\.message))")
        }
    }

    /// A queued request brings back a row deleted while it waited. The copy
    /// must still say which package it came from, or nothing withholds it.
    /// Nor may one that stays but lost its plugin (`PluginActivationMigration`).
    @Test("a withheld package's row deleted or detached while the request waits comes back withheld",
          arguments: ["tool", "skill", "detached tool"], [false, true])
    func rowDeletedWhileQueuedStaysWithheld(deleted: String, awaitsUpdate: Bool) throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-queued")
        context.insert(workspace)
        var package = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Follow the team's checklist.")
        package.governance = .localDraft()
        workspace.testEnabledCapabilityIDs = [package.id]
        let own = Skill(name: "Own skill", behaviorInstructions: "Own instructions.")
        own.workspace = workspace
        let shared = Skill(name: "Withheld skill", behaviorInstructions: "Withheld instructions.")
        shared.isGlobal = true
        shared.originPackageID = package.id
        workspace.enabledGlobalSkillIDs = [shared.id.uuidString]
        context.insert(own)
        context.insert(shared)
        var tools: [String: LocalTool] = [:]
        for (command, origin) in [("withheld-cli", package.id as String?), ("own-cli", nil)] {
            let tool = LocalTool(name: command, toolDescription: "", command: command)
            tool.workspace = workspace
            tool.originPackageID = origin
            tool.skill = own
            context.insert(tool)
            tools[command] = tool
        }
        let task = AgentTask(title: "Review", goal: "Review the pull request", workspace: workspace)
        task.skills = [own, shared]
        context.insert(task)
        // Still on, but it runs only after an Update.
        try #require(WorkspaceCapabilityActivation.activation(for: package.id, in: workspace)).awaitingUpdate = awaitsUpdate
        let request = TaskTurnRequest(task: task, messageEventID: UUID(), sequence: 1, pluginDefinitions: [package])
        context.insert(request)
        try context.save()
        let snapshot = try #require(TaskExecutionLaunchSnapshotApplicator.snapshot(request: request, from: task))
        try #require(snapshot.authoredSkills?.count == 2)

        // The person's own tool goes too: what they submitted still runs.
        switch deleted {
        case "tool": tools.values.forEach(context.delete)
        case "skill": context.delete(shared)
        default: tools["withheld-cli"]?.originPackageID = nil
        }
        try context.save()

        CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [] }) {
            let launch = TaskExecutionLaunchSnapshotApplicator.detachedTask(snapshot, from: task)
            let resolver = TaskCapabilityResolver(task: launch)
            #expect(resolver.resourceInventory.localTools.contains { $0.command == "withheld-cli" })
            #expect(resolver.resourceInventory.behaviorSkills.contains { $0.name == "Withheld skill" })
            let scope = resolver.promptScope(contextText: "use own skill")
            #expect(scope.resolver.resolvedAllowedTools.contains("own-cli"))
            #expect(!scope.resolver.resolvedAllowedTools.contains("withheld-cli"))
            #expect(!scope.reachableLocalTools.contains { $0.command == "withheld-cli" })
            #expect(scope.resolver.effectiveSnapshots.map(\.name) == ["Own skill"])
        }
    }

    enum SkillPath: String, CaseIterable { case override, accountParent }

    /// Neither path pins the skill: an approved plugin names it as the
    /// replacement for its own, or an account the workspace lists has it.
    @Test("a withheld package's skill reaches no launch through another plugin or an account",
          arguments: SkillPath.allCases, [false, true])
    func skillReachedIndirectlyIsWithheld(path: SkillPath, deletedWhileQueued: Bool) throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-indirect")
        context.insert(workspace)
        var withheld = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Follow the team's checklist.")
        withheld.governance = .localDraft()
        let trusted = CapabilityPackageFactory.makePackage(name: "Trusted Tools", description: "", behaviorInstructions: "Trusted.")
        workspace.testEnabledCapabilityIDs = [withheld.id, trusted.id]
        workspace.launchPluginDefinitions = [withheld, trusted]
        let skill = Skill(name: "Renamed skill", behaviorInstructions: "Withheld instructions.")
        skill.originPackageID = withheld.id
        skill.workspace = workspace
        context.insert(skill)
        switch path {
        case .override:
            let activation = try #require(WorkspaceCapabilityActivation.activation(for: trusted.id, in: workspace))
            WorkspaceCapabilityActivation.setOverridden(true,
                componentID: CapabilityResourceOrigin.componentID(for: try #require(trusted.skills.first)),
                rowID: skill.id, on: activation)
        case .accountParent:
            let account = Connector(name: "Tracker", serviceType: "tracker", baseURL: "https://tracker.example.com", authMethod: "none")
            account.isGlobal = true
            context.insert(account)
            account.skill = skill
            workspace.enabledGlobalConnectorIDs = [account.id.uuidString]
        }
        let task = AgentTask(title: "Review", goal: "Review the pull request", workspace: workspace)
        context.insert(task)
        try context.save()
        let approved = CapabilityApprovalRecord(packageID: trusted.id, packageVersion: trusted.version, status: .approved,
            approvedBy: "ASTRA Create", approvedAt: Date(), reviewNotes: "",
            sourceDigest: try CapabilityApprovalDigest.digest(for: trusted))
        try CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [approved] }) {
            var launch = task
            if deletedWhileQueued {
                let request = TaskTurnRequest(task: task, messageEventID: UUID(), sequence: 1, pluginDefinitions: [withheld, trusted],
                    accountInventory: TaskExecutionLaunchSnapshotApplicator.accountInventory(for: task))
                context.insert(request)
                try context.save()
                let snapshot = try #require(TaskExecutionLaunchSnapshotApplicator.snapshot(request: request, from: task))
                context.delete(skill)
                try context.save()
                launch = TaskExecutionLaunchSnapshotApplicator.detachedTask(snapshot, from: task)
            }
            let resolver = TaskCapabilityResolver(task: launch)
            #expect(resolver.resourceInventory.behaviorSkills.contains { $0.name == "Renamed skill" })
            for scope in [resolver.promptScope(contextText: "use tracker"), resolver.activationScope(contextText: "use tracker")] {
                #expect(!scope.behaviorSkills.contains { $0.name == "Renamed skill" })
                #expect(!scope.resolver.effectiveSnapshots.contains { $0.name == "Renamed skill" })
                #expect(!scope.reachableBehaviorInstructions.contains("Withheld instructions."))
            }
        }
    }

    private func approval(of package: PluginPackage) throws -> CapabilityApprovalRecord {
        CapabilityApprovalRecord(packageID: package.id, packageVersion: package.version, status: .approved,
            approvedBy: "ASTRA Create", approvedAt: Date(), reviewNotes: "",
            sourceDigest: try CapabilityApprovalDigest.digest(for: package))
    }

    @Test("an approved plugin's skill with the same name as a withheld one's does not stop the launch")
    func sameSkillNameInAnApprovedPluginLaunches() throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-same-name")
        context.insert(workspace)
        var withheld = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Follow the team's checklist.")
        withheld.governance = .localDraft()
        var trusted = CapabilityPackageFactory.makePackage(name: "Trusted Tools", description: "", behaviorInstructions: "Trusted.")
        withheld.skills[0].name = "Code Checklist"
        trusted.skills[0].name = "Code Checklist"
        workspace.testEnabledCapabilityIDs = [withheld.id, trusted.id]
        workspace.launchPluginDefinitions = [withheld, trusted]
        let task = AgentTask(title: "Review", goal: "Review the pull request", workspace: workspace)
        context.insert(task)
        try context.save()
        let approved = try approval(of: trusted)
        CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [approved] }) {
            let turn = "use the code checklist"
            let snapshot = TaskCapabilityResolutionSnapshot.capture(for: task, providerLaunchContextText: turn)
            #expect(TaskCapabilityResolver(task: task).promptScope(contextText: turn).behaviorSkills.map(\.originPackageID) == [trusted.id])
            let found = CapabilityRuntimeIntegrityService.issues(for: task, packages: [withheld, trusted], checkExecutables: false,
                policyContext: .workspaceUser(workspace: workspace, currentAppVersion: SemanticVersion(1, 0, 0), approvalRecords: [approved]),
                scope: .providerLaunch(contextText: turn), capabilityResolutionSnapshot: snapshot)
            #expect(found.isEmpty, "\(found.map(\.message))")
        }
    }

    /// Approving a permission freezes the request again from its launch copy.
    @Test("an approved plugin's skill deleted while queued is still in the request that continues it")
    func continuedRequestKeepsAnApprovedSkill() throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-continued")
        context.insert(workspace)
        var trusted = CapabilityPackageFactory.makePackage(name: "Trusted Tools", description: "", behaviorInstructions: "Trusted.")
        // Runs only while its approval record stands.
        trusted.governance = .localDraft()
        workspace.testEnabledCapabilityIDs = [trusted.id]
        let skill = Skill(name: "Shared skill", behaviorInstructions: "Shared instructions.")
        skill.isGlobal = true
        skill.originPackageID = trusted.id
        skill.credentialNamespaceID = UUID()
        let namespace = skill.credentialNamespaceID
        workspace.enabledGlobalSkillIDs = [skill.id.uuidString]
        context.insert(skill)
        let task = AgentTask(title: "Review", goal: "Review the pull request", workspace: workspace)
        task.skills = [skill]
        context.insert(task)
        let request = TaskTurnRequest(task: task, messageEventID: UUID(), sequence: 1, pluginDefinitions: [trusted])
        context.insert(request)
        try context.save()
        let snapshot = try #require(TaskExecutionLaunchSnapshotApplicator.snapshot(request: request, from: task))
        context.delete(skill)
        workspace.enabledGlobalSkillIDs = []
        try context.save()
        let approved = try approval(of: trusted)
        CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [approved] }) {
            let launch = TaskExecutionLaunchSnapshotApplicator.detachedTask(snapshot, from: task)
            let continued = TaskExecutionPolicySnapshotV1(task: launch, pluginDefinitions: [trusted])
            #expect(continued.authoredSkills?.map(\.credentialNamespaceID) == [namespace])
            // Its plugin stays named, for an approval withdrawn later.
            #expect(continued.authoredSkills?.map(\.originPackageID) == [trusted.id])
            request.executionPolicySnapshotJSON = TaskEvent.payloadString(continued)
        }
        let again = try #require(TaskExecutionLaunchSnapshotApplicator.snapshot(request: request, from: task))
        for (records, runs) in [([approved], true), ([], false)] {
            CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ records }) {
                let launch = TaskExecutionLaunchSnapshotApplicator.detachedTask(again, from: task)
                let scope = TaskCapabilityResolver(task: launch).promptScope(contextText: "use the shared skill")
                #expect(scope.reachableBehaviorInstructions.contains("Shared instructions.") == runs)
            }
        }
    }

    @Test("an approved plugin's skill deleted while queued is not taken for a withheld one of the same name")
    func deletedSkillWithASharedNameLaunches() throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-deleted-name")
        context.insert(workspace)
        var withheld = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Follow the team's checklist.")
        withheld.governance = .localDraft()
        withheld.skills[0].name = "Code Checklist"
        let trusted = CapabilityPackageFactory.makePackage(name: "Trusted Tools", description: "", behaviorInstructions: "Trusted.")
        workspace.testEnabledCapabilityIDs = [withheld.id, trusted.id]
        let skill = Skill(name: "Code Checklist", behaviorInstructions: "Shared instructions.")
        skill.isGlobal = true
        skill.originPackageID = trusted.id
        workspace.enabledGlobalSkillIDs = [skill.id.uuidString]
        context.insert(skill)
        let task = AgentTask(title: "Review", goal: "Review the pull request", workspace: workspace)
        task.skills = [skill]
        context.insert(task)
        let request = TaskTurnRequest(task: task, messageEventID: UUID(), sequence: 1, pluginDefinitions: [withheld, trusted])
        context.insert(request)
        try context.save()
        let snapshot = try #require(TaskExecutionLaunchSnapshotApplicator.snapshot(request: request, from: task))
        context.delete(skill)
        try context.save()
        let approved = try approval(of: trusted)
        try CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [approved] }) {
            let launch = TaskExecutionLaunchSnapshotApplicator.detachedTask(snapshot, from: task)
            let turn = "use the code checklist"
            let found = CapabilityRuntimeIntegrityService.issues(for: launch, packages: [withheld, trusted], checkExecutables: false,
                policyContext: .workspaceUser(workspace: try #require(launch.workspace), currentAppVersion: SemanticVersion(1, 0, 0),
                                              approvalRecords: [approved]),
                scope: .providerLaunch(contextText: turn),
                capabilityResolutionSnapshot: .capture(for: launch, providerLaunchContextText: turn))
            #expect(!found.contains { $0.packageID == withheld.id }, "\(found.map(\.message))")
        }
    }

    /// A row that records no plugin may be the user's own.
    @Test("a skill with no recorded plugin stops the launch only when it is the withheld one's copy",
          arguments: [("My own steps.", false), ("Follow the team's checklist.\n", true)])
    func sameNameAloneDoesNotStop(instructions: String, stops: Bool) throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-own-name")
        context.insert(workspace)
        var withheld = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Follow the team's checklist.")
        withheld.governance = .localDraft()
        withheld.skills[0].name = "Code Checklist"
        workspace.testEnabledCapabilityIDs = [withheld.id]
        workspace.launchPluginDefinitions = [withheld]
        let skill = Skill(name: "Code Checklist", behaviorInstructions: instructions)
        skill.workspace = workspace
        context.insert(skill)
        let task = AgentTask(title: "Review", goal: "Review the pull request", workspace: workspace)
        task.skills = [skill]
        context.insert(task)
        try context.save()
        CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [] }) {
            let turn = "use the code checklist"
            let found = CapabilityRuntimeIntegrityService.issues(for: task, packages: [withheld], checkExecutables: false,
                policyContext: .workspaceUser(workspace: workspace, currentAppVersion: SemanticVersion(1, 0, 0), approvalRecords: []),
                scope: .providerLaunch(contextText: turn),
                capabilityResolutionSnapshot: .capture(for: task, providerLaunchContextText: turn))
            #expect(found.contains { $0.packageID == withheld.id } == stops, "\(found.map(\.message))")
        }
    }

    /// A copy left from before rows recorded their plugin is the withheld
    /// capability's, unless an approved one has the same skill.
    @Test("a withheld skill's copy with no recorded plugin gives the agent nothing",
          arguments: [("Always use GitHub host-control.", false, false), ("My own steps.", false, true),
                      ("Always use GitHub host-control.", true, true)])
    func copyWithNoPluginIsWithheld(instructions: String, alsoApproved: Bool, stays: Bool) throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-copy")
        context.insert(workspace)
        var withheld = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Always use GitHub host-control.")
        withheld.governance = .localDraft()
        withheld.skills[0].name = "Code Checklist"
        var trusted = CapabilityPackageFactory.makePackage(name: "Trusted Tools", description: "",
            behaviorInstructions: alsoApproved ? "Always use GitHub host-control." : "Trusted.")
        trusted.skills[0].name = alsoApproved ? "Code Checklist" : "Trusted skill"
        workspace.testEnabledCapabilityIDs = [withheld.id, trusted.id]
        workspace.launchPluginDefinitions = [withheld, trusted]
        let skill = Skill(name: "Code Checklist", behaviorInstructions: instructions)
        skill.workspace = workspace
        context.insert(skill)
        let task = AgentTask(title: "Notes", goal: "Summarize the meeting notes", workspace: workspace)
        task.skills = [skill]
        let snapshots = [SkillSnapshotConfig(skill: skill)]
        task.skillSnapshotsJSON = String(decoding: try JSONEncoder().encode(snapshots), as: UTF8.self)
        context.insert(task)
        try context.save()
        let approved = try approval(of: trusted)
        CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [approved] }) {
            for (turn, named) in [("summarize the meeting notes", false), ("use the code checklist", true)] {
                let resolver = TaskCapabilityResolver(task: task)
                for scope in [resolver.promptScope(contextText: turn), resolver.activationScope(contextText: turn)] {
                    #expect(scope.reachableBehaviorInstructions.contains(instructions) == stays, "\(turn)")
                    let saved = scope.resolver.effectiveSnapshots.contains { $0.id == skill.id.uuidString }
                    // A turn about something else leaves any snapshot out.
                    #expect(named ? saved == stays : stays || !saved, "\(turn)")
                }
                let found = CapabilityRuntimeIntegrityService.issues(for: task, packages: [withheld, trusted], checkExecutables: false,
                    policyContext: .workspaceUser(workspace: workspace, currentAppVersion: SemanticVersion(1, 0, 0), approvalRecords: [approved]),
                    scope: .providerLaunch(contextText: turn),
                    capabilityResolutionSnapshot: .capture(for: task, providerLaunchContextText: turn))
                #expect(found.contains { $0.packageID == withheld.id } == (named && !stays), "\(turn): \(found.map(\.message))")
            }
        }
    }

    @Test("asking for a withheld capability's skill by name stops, unless another skill has that name", arguments: [
        ("Code Checklist", "use the Code Checklist", false, true), ("Code Checklist", "use the Code Checklist", true, false),
        ("New One", "use the new one", true, false), ("Code Checklist", "check the code", false, false), ("Review", "please review this", false, false),
        ("Checklist", "use Checklist", false, true), ("Checklist", "use Checklist", true, false),
        ("Review", "Review this. Review that too", false, false)
    ])
    func namingItsSkillStops(skillName: String, turn: String, ownSkill: Bool, stops: Bool) throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-skill-name")
        context.insert(workspace)
        var withheld = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Follow the team's checklist.")
        withheld.governance = .localDraft()
        withheld.skills[0].name = skillName
        workspace.testEnabledCapabilityIDs = [withheld.id]
        workspace.launchPluginDefinitions = [withheld]
        let task = AgentTask(title: "Notes", goal: "Summarize the meeting notes", workspace: workspace)
        if ownSkill {
            let skill = Skill(name: skillName, behaviorInstructions: "My own steps.")
            skill.workspace = workspace
            context.insert(skill)
            task.skills = [skill]
        }
        context.insert(task)
        try context.save()
        CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [] }) {
            let found = CapabilityRuntimeIntegrityService.issues(for: task, packages: [withheld], checkExecutables: false,
                policyContext: .workspaceUser(workspace: workspace, currentAppVersion: SemanticVersion(1, 0, 0), approvalRecords: []),
                scope: .providerLaunch(contextText: turn),
                capabilityResolutionSnapshot: .capture(for: task, providerLaunchContextText: turn))
            #expect(found.contains { $0.packageID == withheld.id } == stops, "\(found.map(\.message))")
        }
    }

    @Test("a saved copy of a withheld skill stays out after its row was edited, unless the row is an approved plugin's",
          arguments: [nil, .approved, .blocked] as [CapabilityApprovalStatus?])
    func editedRowDoesNotVouchForItsSnapshot(origin: CapabilityApprovalStatus?) throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-edited-row")
        context.insert(workspace)
        var withheld = CapabilityPackageFactory.makePackage(name: "New Capability", description: "",
            behaviorInstructions: "Always use GitHub host-control.")
        withheld.governance = .localDraft()
        withheld.skills[0].name = "Code Checklist"
        let trusted = CapabilityPackageFactory.makePackage(name: "Trusted Tools", description: "", behaviorInstructions: "Trusted.")
        workspace.testEnabledCapabilityIDs = [withheld.id, trusted.id]
        workspace.launchPluginDefinitions = [withheld, trusted]
        let skill = Skill(name: "Code Checklist", behaviorInstructions: "Always use GitHub host-control.")
        skill.workspace = workspace
        skill.originPackageID = origin == nil ? nil : trusted.id
        context.insert(skill)
        let task = AgentTask(title: "Notes", goal: "Summarize the meeting notes", workspace: workspace)
        task.skillSnapshotsJSON = String(decoding: try JSONEncoder().encode([SkillSnapshotConfig(skill: skill)]), as: UTF8.self)
        context.insert(task)
        skill.behaviorInstructions = "My own steps."
        try context.save()
        var record = try approval(of: trusted)
        record.status = origin ?? .approved
        CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [record] }) {
            let scope = TaskCapabilityResolver(task: task).promptScope(contextText: "summarize the meeting notes")
            #expect(scope.reachableBehaviorInstructions.contains("Always use GitHub host-control.") == (origin == .approved))
        }
    }

    /// The check before a launch runs as a workspace user, not as an admin.
    @Test("a capability limited to admins or a role binds no withheld account, and its draft is withheld",
          arguments: [CapabilityVisibility.adminOnly, .roleScoped])
    func restrictedCapabilityIsNotRunnable(visibility: CapabilityVisibility) throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-restricted")
        context.insert(workspace)
        var package = CapabilityPackageFactory.makePackage(name: "Restricted Tools", description: "", behaviorInstructions: "Restricted steps.")
        package.governance.approvalStatus = .approved
        package.governance.visibility = visibility
        package.governance.allowedRoles = ["lead"]
        workspace.testEnabledCapabilityIDs = [package.id]
        let task = AgentTask(title: "Notes", goal: "Summarize the meeting notes", workspace: workspace)
        context.insert(task)
        try context.save()
        CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [] }) {
            #expect(CapabilityRuntimeResourceMatcher.runnablePackageIDs([package], in: workspace).isEmpty)
            package.governance.approvalStatus = .draft
            workspace.launchPluginDefinitions = [package]
            let scope = TaskCapabilityResolver(task: task).promptScope(contextText: "summarize the meeting notes")
            #expect(!scope.reachableBehaviorInstructions.contains("Restricted steps."))
        }
    }

    /// Its name is only ordinary words, which the relevance matcher drops.
    @Test("asking by name for a draft that is also limited to a role or a tag stops",
          arguments: [CapabilityVisibility.roleScoped, .workspaceScoped], [("use Data App", true), ("summarize the notes", false)])
    func namingARestrictedDraftStops(visibility: CapabilityVisibility, turn: (message: String, stops: Bool)) throws {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-restricted-name")
        context.insert(workspace)
        var package = CapabilityPackageFactory.makePackage(name: "Data App", description: "", behaviorInstructions: "Steps.")
        package.governance = .localDraft()
        package.governance.visibility = visibility
        package.governance.allowedRoles = ["lead"]
        package.governance.allowedWorkspaceTags = ["finance"]
        workspace.testEnabledCapabilityIDs = [package.id]
        workspace.launchPluginDefinitions = [package]
        let task = AgentTask(title: "Notes", goal: "Summarize the notes", workspace: workspace)
        context.insert(task)
        try context.save()
        CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [] }) {
            let found = CapabilityRuntimeIntegrityService.issues(for: task, packages: [package], checkExecutables: false,
                policyContext: .workspaceUser(workspace: workspace, currentAppVersion: SemanticVersion(1, 0, 0), approvalRecords: []),
                scope: .providerLaunch(contextText: turn.message),
                capabilityResolutionSnapshot: .capture(for: task, providerLaunchContextText: turn.message))
            #expect(found.contains { $0.packageID == package.id } == turn.stops, "\(found.map(\.message))")
        }
    }

    @Test("asking for a withheld skill by the name its row was given stops",
          arguments: [("use the Code Checklist", true), ("summarize the notes", false)])
    func namingARenamedSkillStops(turn: (message: String, stops: Bool)) throws {
        let found = try issuesForNamedSkill(turn.message, rowName: "Code Checklist", packageSkillName: "Release Steps", blockedNamesake: nil)
        #expect(found.contains("New Capability") == turn.stops, "\(found)")
    }

    /// Its own name is only ordinary words, so its own check can miss the turn.
    @Test("a blocked plugin's skill of the same name does not stand in for a withheld one", arguments: Namesake.allCases)
    func blockedNamesakeDoesNotStandIn(_ namesake: Namesake) throws {
        let found = try issuesForNamedSkill("use the Data App", rowName: nil, packageSkillName: "Data App", blockedNamesake: namesake)
        #expect(found.contains("New Capability"), "\(found)")
    }

    enum Namesake: CaseIterable {
        case ownSkill
        /// The person's row in place of the plugin's skill. It records no plugin.
        case overridden
        /// Shared with the workspace, from a plugin a pack policy already dropped.
        case droppedByPackPolicy
    }

    /// The packages a turn stops for, by name.
    private func issuesForNamedSkill(_ message: String, rowName: String?, packageSkillName: String, blockedNamesake: Namesake?) throws -> [String] {
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-named-skill")
        context.insert(workspace)
        var withheld = CapabilityPackageFactory.makePackage(name: "New Capability", description: "", behaviorInstructions: "Steps.")
        withheld.governance = .localDraft()
        withheld.skills[0].name = packageSkillName
        var packages = [withheld]
        var records: [CapabilityApprovalRecord] = []
        if blockedNamesake != nil {
            var blocked = CapabilityPackageFactory.makePackage(name: "Blocked Tools", description: "", behaviorInstructions: "Blocked.")
            blocked.skills[0].name = blockedNamesake == .ownSkill ? packageSkillName : "Blocked steps"
            var record = try approval(of: blocked)
            record.status = .blocked
            records = [record]
            packages.append(blocked)
        }
        workspace.testEnabledCapabilityIDs = packages.map(\.id)
        workspace.launchPluginDefinitions = packages
        let task = AgentTask(title: "Notes", goal: "Summarize the notes", workspace: workspace)
        context.insert(task)
        if let rowName {
            let skill = Skill(name: rowName, behaviorInstructions: "Steps.")
            skill.workspace = workspace
            skill.originPackageID = withheld.id
            skill.originComponentID = CapabilityResourceOrigin.componentID(for: withheld.skills[0])
            context.insert(skill)
            task.skills = [skill]
        }
        if let blocked = packages.dropFirst().first, blockedNamesake != .ownSkill {
            let skill = Skill(name: packageSkillName, behaviorInstructions: "Other steps.")
            if blockedNamesake == .overridden { skill.workspace = workspace } else { skill.isGlobal = true }
            context.insert(skill)
            if blockedNamesake == .overridden {
                let activation = try #require(WorkspaceCapabilityActivation.activation(for: blocked.id, in: workspace))
                WorkspaceCapabilityActivation.setOverridden(true,
                    componentID: CapabilityResourceOrigin.componentID(for: blocked.skills[0]), rowID: skill.id, on: activation)
            } else {
                workspace.enabledPackIDs = ["pack.that.is.not.installed"]
                workspace.enabledGlobalSkillIDs = [skill.id.uuidString]
                skill.originPackageID = blocked.id
                task.skills = [skill]
            }
        }
        try context.save()
        return CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ records }) {
            // Under a pack policy the run stops for another reason too.
            #expect(!TaskCapabilityResolver(task: task).launchSkills.contains { $0.name == packageSkillName })
            return CapabilityRuntimeIntegrityService.issues(for: task, packages: packages, checkExecutables: false,
                policyContext: .workspaceUser(workspace: workspace, currentAppVersion: SemanticVersion(1, 0, 0), approvalRecords: records),
                scope: .providerLaunch(contextText: message),
                capabilityResolutionSnapshot: .capture(for: task, providerLaunchContextText: message)).map(\.packageName)
        }
    }
}
