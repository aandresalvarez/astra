import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// When a turn asks for a capability that waits for approval, and what such a
/// capability can still hand to the agent.
@Suite("Unapproved capability: asking for it, and what it leaves behind")
@MainActor
struct UnapprovedCapabilityAuditTests {
    @MainActor
    private final class Fixture {
        let container: ModelContainer
        let workspace: Workspace
        let task: AgentTask
        var packages: [PluginPackage] = []
        var records: [CapabilityApprovalRecord] = []
        var context: ModelContext { container.mainContext }

        init() throws {
            container = try ModelContainer(for: ASTRASchema.current,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            workspace = Workspace(name: "Reviewer", primaryPath: "/tmp/unapproved-audit")
            task = AgentTask(title: "Notes", goal: "Summarize the notes", workspace: workspace)
            container.mainContext.insert(workspace)
            container.mainContext.insert(task)
        }

        func enable(_ packages: PluginPackage..., approved: [PluginPackage] = []) throws {
            self.packages = packages + approved
            workspace.testEnabledCapabilityIDs = self.packages.map(\.id)
            workspace.launchPluginDefinitions = self.packages
            records = try approved.map {
                CapabilityApprovalRecord(packageID: $0.id, packageVersion: $0.version, status: .approved,
                    approvedBy: "ASTRA Create", approvedAt: Date(), reviewNotes: "",
                    sourceDigest: try CapabilityApprovalDigest.digest(for: $0))
            }
        }

        /// The packages a turn stops for. The turn goes through the same
        /// resolver as a real one.
        func stops(_ message: String) throws -> [String] {
            try context.save()
            return CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [records] in records }) {
                let snapshot = TaskCapabilityResolutionSnapshot.capture(for: task, providerLaunchContextText: message,
                    turnIntentSnapshot: TaskTurnIntentResolver.preview(for: task, acceptedTurn: message))
                return CapabilityRuntimeIntegrityService.issues(for: task, packages: packages, checkExecutables: false,
                    policyContext: .workspaceUser(workspace: workspace, currentAppVersion: SemanticVersion(1, 0, 0), approvalRecords: records),
                    scope: .providerLaunch(contextText: message), capabilityResolutionSnapshot: snapshot).map(\.packageName)
            }
        }

        func scope(_ message: String = "summarize the notes") throws -> TaskCapabilityPromptScope {
            try context.save()
            return CapabilityRuntimeResourceMatcher.withApprovalRecordsLoaderForTesting({ [records] in records }) {
                TaskCapabilityResolver(task: task).activationScope(contextText: message)
            }
        }
    }

    private func draft(_ name: String = "New Capability", instructions: String = "Steps.") -> PluginPackage {
        var package = CapabilityPackageFactory.makePackage(name: name, description: "", behaviorInstructions: instructions)
        package.governance = .localDraft()
        return package
    }

    private func approvedPackage(_ name: String = "Trusted Tools", skill: String = "Trusted skill") -> PluginPackage {
        var package = CapabilityPackageFactory.makePackage(name: name, description: "", behaviorInstructions: "Trusted.")
        package.skills[0].name = skill
        return package
    }

    private func ledgerTool(_ name: String = "Ledger Export") -> PluginLocalTool {
        PluginLocalTool(name: name, description: "", icon: "terminal", toolType: "cli", command: "ledger-cli", arguments: "export")
    }

    // MARK: Asking for it

    @Test("a one-word name is asked for only when written as a name", arguments: [
        ("Review", "okay new one to review", false), ("Review", "Review the PR", false), ("Review", "use Review on this", true),
        ("Review", "Fix the login bug\nReview the changes", false), ("Review", "Two things:\n- Review the PR", false),
        ("Review", "1) Review the PR", false), ("Review", "## Review\nthe PR", false), ("Review", "**Review** the PR", false),
        ("Review", "\"Review the PR\" is the title", false), ("Review", "use **Review**", true), ("Review", "use \"Review\"", true),
        ("REDCap", "check redcap", true), ("GitHub", "look at https://github.com/example/repo/pull/3", false),
        ("Data App", "look at https://example.com/team/data-app/pull/3", false), ("Data App", "use data app", true),
        ("Google Drive", "review src/google-drive.md", false), ("Google Drive", "review google-drive.md", false),
        ("レビュー", "review https://example.com/レビュー", false), ("レビュー", "docs/レビュー.md を確認", false),
        ("Data App", "see https://example.com/a, then use Data App", true), ("Checklist", "run /Checklist", true),
        ("Checklist", "please review Checklist.md", false), ("Google Drive", "please review google-drive.markdown", false),
        ("Checklist", "first use Checklist.Then stop", true), ("Node.js", "use Node.js for this", true),
        ("Node.js", "please review Node.js.md", false), ("Node.js", "please review my-node.js", false),
        ("Node.js", "first use node.js.", true), ("Acme Node.js Tools", "use acme node.js tools", true)
    ])
    func oneWordNames(name: String, message: String, stops: Bool) throws {
        let fixture = try Fixture()
        try fixture.enable(draft(name))
        #expect(try fixture.stops(message).contains(name) == stops)
    }

    @Test("a plain request counts in any case", arguments: [
        ("use jira", true), ("please use jira to list my tickets", true), ("usa jira para ver mis tareas", true),
        ("list tickets using jira.", true), ("we use jira tickets as titles", false), ("what is jira", false)
    ])
    func plainRequest(message: String, stops: Bool) throws {
        let fixture = try Fixture()
        try fixture.enable(draft("Jira"))
        #expect(try fixture.stops(message).contains("Jira") == stops)
    }

    @Test("a plain request counts with or without accents", arguments: ["usa nómina para mayo", "usa nomina"])
    func plainRequestWithAccents(message: String) throws {
        let fixture = try Fixture()
        try fixture.enable(draft("Nómina"))
        #expect(try fixture.stops(message) == ["Nómina"])
    }

    @Test("the name of the service it connects to counts in any case and place", arguments: [
        ("Jira: list my assigned tickets", true), ("list my jira tickets", true), ("summarize the notes", false)
    ])
    func serviceName(message: String, stops: Bool) throws {
        let fixture = try Fixture()
        var package = draft("Jira")
        package.connectors = [PluginConnector(name: "Jira", serviceType: "jira", icon: "link", description: "",
            baseURL: "https://jira.example.com", authMethod: "none", credentialHints: [], configHints: [], notes: "")]
        try fixture.enable(package)
        #expect(try fixture.stops(message).contains("Jira") == stops)
    }

    @Test("a tag counts only in a plain request", arguments: [
        ("review the pull requests", false), ("help with project management", false),
        ("list my google drive files", false), ("use google drive to find it", true)
    ])
    func tags(message: String, stops: Bool) throws {
        let fixture = try Fixture()
        var package = draft()
        package.tags = ["pull-requests", "project management", "google-drive"]
        try fixture.enable(package)
        #expect(try fixture.stops(message).contains(package.name) == stops)
    }

    @Test("\"try again\" keeps the line breaks of the message it repeats", arguments: [
        "Summarize the notes", "Fix the login bug Review the changes"
    ])
    func retryKeepsLines(goal: String) throws {
        let fixture = try Fixture()
        fixture.task.goal = goal
        try fixture.enable(draft("Review"))
        fixture.context.insert(TaskEvent(task: fixture.task, eventType: TaskEventTypes.Conversation.userMessage,
                                         payload: "Fix the login bug\nReview the changes"))
        #expect(try fixture.stops("try again").isEmpty)
    }

    @Test("a name in the middle of a very long message counts")
    func nameInALongMessage() throws {
        let fixture = try Fixture()
        try fixture.enable(draft())
        let filler = String(repeating: "some ordinary notes ", count: 300)
        #expect(try fixture.stops(filler + "use New Capability " + filler) == ["New Capability"])
    }

    /// Both are cut in the middle, where they differ.
    @Test("\"try again\" reads the message it repeats, not one that starts and ends the same", arguments: [true, false], [true, false])
    func retryOfALongMessage(asks: Bool, otherIsGoal: Bool) throws {
        let fixture = try Fixture()
        try fixture.enable(draft())
        let filler = String(repeating: "some ordinary notes ", count: 300)
        let asking = filler + "use New Capability " + filler, plain = filler + "use nothing at all " + filler
        let other = asks ? plain : asking
        if otherIsGoal {
            fixture.task.goal = other
        } else {
            let earlier = TaskEvent(task: fixture.task, eventType: TaskEventTypes.Conversation.userMessage, payload: other)
            earlier.timestamp = Date(timeIntervalSinceNow: -60)
            fixture.context.insert(earlier)
        }
        fixture.context.insert(TaskEvent(task: fixture.task, eventType: TaskEventTypes.Conversation.userMessage,
                                         payload: asks ? asking : plain))
        #expect(try fixture.stops("try again").isEmpty == !asks)
    }

    @Test("a plain request for its tool stops", arguments: [
        ("use ledger", true), ("usa ledger para mayo", true), ("update the ledger", false)
    ])
    func plainToolRequest(message: String, stops: Bool) throws {
        let fixture = try Fixture()
        var package = draft()
        package.localTools = [ledgerTool("Ledger")]
        try fixture.enable(package)
        #expect(try fixture.stops(message).contains(package.name) == stops)
    }

    @Test("a plain request for the service only it connects to stops", arguments: [
        ("use jira", "jira", false, true), ("use google drive for this", "google-drive", false, true), ("use jira", "jira", true, false),
        ("fix the jira link in the readme", "jira", false, false), ("use custom", "custom", false, false)
    ])
    func plainServiceRequest(message: String, service: String, ownAccount: Bool, stops: Bool) throws {
        let fixture = try Fixture()
        var package = draft()
        package.connectors = [PluginConnector(name: "Work Tickets", serviceType: service, icon: "link", description: "",
            baseURL: "https://tickets.example.com", authMethod: "none", credentialHints: [], configHints: [], notes: "")]
        try fixture.enable(package)
        if ownAccount { addOwnAccount(service: service, to: fixture) }
        #expect(try fixture.stops(message).contains(package.name) == stops)
    }

    @Test("the person's own account answers for its service, whatever the draft is called", arguments: [true, false])
    func ownAccountAnswersForTheService(ownAccount: Bool) throws {
        let fixture = try Fixture()
        var package = draft("Jira")
        package.connectors = [PluginConnector(name: "Jira", serviceType: "jira", icon: "link", description: "",
            baseURL: "https://jira.example.com", authMethod: "none", credentialHints: [], configHints: [], notes: "")]
        try fixture.enable(package)
        if ownAccount { addOwnAccount(service: "jira", to: fixture) }
        #expect(try fixture.stops("list my jira tickets").isEmpty == ownAccount)
    }

    private func addOwnAccount(service: String, to fixture: Fixture) {
        let own = Connector(name: "My tickets", serviceType: service, connectorDescription: "",
            baseURL: "https://tickets.example.com", authMethod: "none")
        own.workspace = fixture.workspace
        fixture.context.insert(own)
    }

    @Test("asking for its account, tool or server by name stops", arguments: [
        ("list my open tickets in Acme Tracker", true), ("run Ledger Export for May", true), ("ask the Records Server", true),
        ("use ledger export as the title", false), ("summarize the notes", false)
    ])
    func namingAResource(message: String, stops: Bool) throws {
        let fixture = try Fixture()
        var package = draft()
        package.connectors = [PluginConnector(name: "Acme Tracker", serviceType: "acme", icon: "link", description: "",
            baseURL: "https://acme.example.com", authMethod: "none", credentialHints: [], configHints: [], notes: "")]
        package.localTools = [ledgerTool()]
        package.mcpServers = [PluginMCPServer(id: "records", displayName: "Records Server", transport: .stdio, command: "records")]
        try fixture.enable(package)
        #expect(try fixture.stops(message).contains(package.name) == stops)
    }

    @Test("the person's own account of that service does not make the turn ask for the draft")
    func ownAccountAnswersForItself() throws {
        let fixture = try Fixture()
        var package = draft()
        package.connectors = [PluginConnector(name: "Acme Tracker", serviceType: "acme", icon: "link", description: "",
            baseURL: "https://acme.example.com", authMethod: "none", credentialHints: [], configHints: [], notes: "")]
        try fixture.enable(package)
        let own = Connector(name: "Work tickets", serviceType: "acme", connectorDescription: "",
            baseURL: "https://acme.example.com", authMethod: "none")
        own.workspace = fixture.workspace
        fixture.context.insert(own)
        #expect(try fixture.stops("list my open tickets in Acme Tracker").isEmpty)
    }

    enum AccountPath: CaseIterable { case listed, boundByApproved }

    /// The account was created by the draft, which no longer binds it.
    @Test("asking for an account it created stops, unless an approved plugin binds it", arguments: AccountPath.allCases)
    func namingAnAccountItCreated(_ path: AccountPath) throws {
        let fixture = try Fixture()
        var package = draft()
        if path == .boundByApproved {
            package.connectors = [PluginConnector(name: "Work Tickets", serviceType: "other", icon: "link", description: "",
                baseURL: "https://tickets.example.com", authMethod: "none", credentialHints: [], configHints: [], notes: "")]
        }
        var trusted = approvedPackage()
        trusted.connectors = [PluginConnector(name: "Tracker", serviceType: "tracker", icon: "link", description: "",
            baseURL: "https://tracker.example.com", authMethod: "none", credentialHints: [], configHints: [], notes: "")]
        try fixture.enable(package, approved: [trusted])
        let account = Connector(name: "Work Tickets", serviceType: "tracker", connectorDescription: "",
            baseURL: "https://tracker.example.com", authMethod: "none")
        account.originPackageID = package.id
        account.isGlobal = true
        fixture.context.insert(account)
        if path == .listed {
            fixture.workspace.enabledGlobalConnectorIDs = [account.id.uuidString]
        } else {
            WorkspaceCapabilityActivation.bind(account,
                toComponent: CapabilityResourceOrigin.componentID(for: trusted.connectors[0]),
                of: try #require(WorkspaceCapabilityActivation.activation(for: trusted.id, in: fixture.workspace)))
        }
        #expect(try fixture.scope().reachableConnectors.contains { $0.id == account.id } == (path == .boundByApproved))
        #expect(try fixture.stops("use Work Tickets").contains(package.name) == (path == .listed))
        #expect(try !fixture.stops("summarize the notes").contains(package.name))
    }

    @Test("asking for the row that replaced its skill stops")
    func namingAReplacement() throws {
        let fixture = try Fixture()
        let package = draft()
        try fixture.enable(package)
        let row = Skill(name: "Closing Steps", behaviorInstructions: "My own steps.")
        row.workspace = fixture.workspace
        fixture.context.insert(row)
        let activation = try #require(WorkspaceCapabilityActivation.activation(for: package.id, in: fixture.workspace))
        WorkspaceCapabilityActivation.setOverridden(true,
            componentID: CapabilityResourceOrigin.componentID(for: package.skills[0]), rowID: row.id, on: activation)
        #expect(try fixture.stops("use the closing steps") == ["New Capability"])
        #expect(try fixture.stops("summarize the notes").isEmpty)
    }

    @Test("an approved capability with the same name or tag answers for it", arguments: [true, false])
    func approvedNamesake(approved: Bool) throws {
        let fixture = try Fixture()
        var copy = draft("Google Drive")
        copy.id = "draft-drive"
        copy.tags = ["google-drive"]
        var trusted = approvedPackage("Google Drive", skill: "Drive steps")
        trusted.id = "trusted-drive"
        trusted.tags = ["google-drive"]
        if approved { try fixture.enable(copy, approved: [trusted]) } else { try fixture.enable(copy) }
        #expect(try fixture.stops("list my google drive files").isEmpty == approved)
    }

    // MARK: Not stopping for anything else

    @Test("a draft that is blocked for another reason too stops only a turn about it",
          arguments: [("fix the typo in the readme", false), ("use New Capability", true)])
    func secondBlocker(message: String, stops: Bool) throws {
        let fixture = try Fixture()
        var package = draft()
        package.minAppVersion = "99.0.0"
        package.localTools = [ledgerTool()]
        try fixture.enable(package)
        let scope = try fixture.scope(message)
        #expect(!scope.reachableLocalTools.contains { $0.name == "Ledger Export" })
        #expect(!scope.reachableBehaviorInstructions.contains { $0.contains("Steps.") })
        #expect(try fixture.stops(message).contains(package.name) == stops)
    }

    @Test("a draft under a pack that is not installed stops only a turn about it",
          arguments: [("fix the typo in the readme", false), ("use New Capability", true)])
    func packRestriction(message: String, stops: Bool) throws {
        let fixture = try Fixture()
        fixture.workspace.enabledPackIDs = ["pack.that.is.not.installed"]
        try fixture.enable(draft())
        #expect(try fixture.stops(message).contains("New Capability") == stops)
    }

    @Test("a queued request goes on after a capability it does not name changed without approval",
          arguments: [("fix the typo in the readme", false), ("use New Capability", true)])
    func changedDefinitionWhileQueued(message: String, stops: Bool) throws {
        let fixture = try Fixture()
        let package = draft()
        try fixture.enable(package)
        let activation = try #require(WorkspaceCapabilityActivation.activation(for: package.id, in: fixture.workspace))
        activation.awaitingUpdate = true
        activation.launchWorkspaceID = fixture.workspace.id
        #expect(PluginRuntimeProjection.awaitsUpdate(activation, to: package))
        #expect(try fixture.stops(message).contains(package.name) == stops)
    }

    // MARK: What it leaves behind

    @Test("a copy with its denied tools folded into the text is still the draft's", arguments: [true, false])
    func foldedCopyIsWithheld(pinned: Bool) throws {
        let fixture = try Fixture()
        var package = draft(instructions: "Withheld steps.")
        package.skills[0].disallowedTools = ["Bash", "Write"]
        try fixture.enable(package)
        let row = Skill(name: package.skills[0].name,
                        behaviorInstructions: "Withheld steps.\nDo NOT use these tools: Bash, Write.")
        row.workspace = fixture.workspace
        fixture.context.insert(row)
        if pinned { fixture.task.skills = [row] }
        fixture.task.skillSnapshotsJSON = String(decoding: try JSONEncoder().encode([SkillSnapshotConfig(skill: row)]), as: UTF8.self)
        let scope = try fixture.scope("summarize with the steps")
        #expect(!scope.reachableBehaviorInstructions.contains { $0.contains("Withheld steps.") })
        #expect(!scope.resolver.effectiveSnapshots.contains { $0.behaviorInstructions.contains("Withheld steps.") })
    }

    enum ToolCopy: CaseIterable { case standalone, shared, edited, alsoApproved }

    @Test("a copy of its tool that records no plugin is withheld, the person's own is not", arguments: ToolCopy.allCases)
    func toolCopy(_ copy: ToolCopy) throws {
        let fixture = try Fixture()
        var package = draft()
        package.localTools = [ledgerTool()]
        var trusted = approvedPackage()
        if copy == .alsoApproved { trusted.localTools = [ledgerTool()] }
        try fixture.enable(package, approved: [trusted])
        let tool = LocalTool(name: "Ledger Export", toolDescription: "", icon: "terminal", toolType: "cli",
                             command: "ledger-cli", arguments: copy == .edited ? "export --mine" : "export")
        if copy == .shared {
            tool.isGlobal = true
            fixture.workspace.enabledGlobalToolIDs = [tool.id.uuidString]
        } else {
            tool.workspace = fixture.workspace
        }
        fixture.context.insert(tool)
        let reached = try fixture.scope().reachableLocalTools.contains { $0.id == tool.id }
        #expect(reached == (copy == .edited || copy == .alsoApproved))
    }

    enum SavedTool: CaseIterable { case draftCopy, own, alsoApproved }

    /// The task saved the skill before the person changed the tool's command.
    @Test("a saved copy of its tool is withheld though the tool was edited since", arguments: SavedTool.allCases)
    func savedToolCopy(_ saved: SavedTool) throws {
        let fixture = try Fixture()
        var package = draft()
        package.localTools = [ledgerTool()]
        var trusted = approvedPackage()
        if saved == .alsoApproved { trusted.localTools = [ledgerTool()] }
        try fixture.enable(package, approved: [trusted])
        let skill = Skill(name: "My steps", behaviorInstructions: "Mine.")
        let tool = LocalTool(name: "Ledger Export", toolDescription: "", icon: "terminal", toolType: "cli",
                             command: saved == .own ? "my-cli" : "ledger-cli", arguments: "export")
        skill.workspace = fixture.workspace
        fixture.context.insert(skill)
        tool.workspace = fixture.workspace
        fixture.context.insert(tool)
        tool.skill = skill
        try fixture.context.save()
        fixture.task.skillSnapshotsJSON = String(decoding: try JSONEncoder().encode([SkillSnapshotConfig(skill: skill)]), as: UTF8.self)
        tool.command = "another-cli"

        let resolver = try fixture.scope("use my steps").resolver
        let commands = resolver.effectiveSnapshots.flatMap { $0.localToolSnapshots ?? [] }.map(\.command)
        #expect(commands.contains(saved == .own ? "my-cli" : "ledger-cli") == (saved != .draftCopy))
        #expect(resolver.effectiveSnapshots.contains { $0.name == "My steps" })
        #expect(resolver.resolvedAllowedTools.contains { $0.contains("ledger-cli") } == (saved == .alsoApproved))
    }

    enum Attachment: CaseIterable { case onlyAttached, listed, component }

    /// An approved plugin uses the draft's skill in place of its own.
    @Test("what is attached to a withheld override comes only if it is selected another way", arguments: Attachment.allCases)
    func attachedToAWithheldOverride(_ path: Attachment) throws {
        let fixture = try Fixture()
        let package = draft()
        var trusted = approvedPackage()
        trusted.localTools = [ledgerTool("Trusted tool")]
        trusted.connectors = [PluginConnector(name: "Tracker", serviceType: "tracker", icon: "link", description: "",
            baseURL: "https://tracker.example.com", authMethod: "none", credentialHints: [], configHints: [], notes: "")]
        try fixture.enable(package, approved: [trusted])
        let row = Skill(name: "Draft steps", behaviorInstructions: "Steps.")
        row.workspace = fixture.workspace
        row.originPackageID = package.id
        fixture.context.insert(row)
        let tool = LocalTool(name: "Attached", toolDescription: "", command: "attached-cli")
        let account = Connector(name: "Attached account", serviceType: "tracker", connectorDescription: "",
            baseURL: "https://tracker.example.com", authMethod: "none")
        fixture.context.insert(tool)
        fixture.context.insert(account)
        if path == .listed {
            tool.isGlobal = true
            account.isGlobal = true
            fixture.workspace.enabledGlobalToolIDs = [tool.id.uuidString]
            fixture.workspace.enabledGlobalConnectorIDs = [account.id.uuidString]
        } else {
            tool.workspace = fixture.workspace
            account.workspace = fixture.workspace
        }
        tool.skill = row
        account.skill = row
        let activation = try #require(WorkspaceCapabilityActivation.activation(for: trusted.id, in: fixture.workspace))
        WorkspaceCapabilityActivation.setOverridden(true,
            componentID: CapabilityResourceOrigin.componentID(for: trusted.skills[0]), rowID: row.id, on: activation)
        if path == .component {
            WorkspaceCapabilityActivation.setOverridden(true,
                componentID: CapabilityResourceOrigin.componentID(for: trusted.localTools[0]), rowID: tool.id, on: activation)
            WorkspaceCapabilityActivation.bind(account,
                toComponent: CapabilityResourceOrigin.componentID(for: trusted.connectors[0]), of: activation)
        }
        let scope = try fixture.scope()
        #expect(!scope.behaviorSkills.contains { $0.id == row.id })
        #expect(scope.reachableLocalTools.contains { $0.id == tool.id } == (path != .onlyAttached))
        #expect(scope.reachableConnectors.contains { $0.id == account.id } == (path != .onlyAttached))
        #expect(path == .component || scope.reachableLocalTools.contains { $0.name == "Trusted tool" })
    }
}
