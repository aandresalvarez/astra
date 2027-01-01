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
}
