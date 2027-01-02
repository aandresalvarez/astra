import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
import ASTRACore

/// The capabilities that the header of a workspace counts and its Overview names.
@Suite("Workspace home capability rows")
@MainActor
struct WorkspaceHomeCapabilityRowsTests {
    /// Retained for the process: a released container traps a later suite.
    private static var retained: [ModelContainer] = []

    private static func makeWorkspace(enabled: [String]) throws -> Workspace {
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        retained.append(container)
        let workspace = Workspace(name: "Home Rows", primaryPath: "/tmp/home-capability-rows")
        container.mainContext.insert(workspace)
        workspace.testEnabledCapabilityIDs = enabled
        return workspace
    }

    private static func rows(of workspace: Workspace, catalog packages: [PluginPackage]) -> [WorkspaceHomeCapabilityRow] {
        WorkspaceCapabilityFacts(
            workspace: workspace, globalSkills: [], globalConnectors: [], globalTools: [],
            catalog: ApprovedCapabilitiesSnapshot(packages: packages, records: [], packPolicy: .empty)
        ).homeRows
    }

    private static func skillOnlyPackage(id: String, name: String) -> PluginPackage {
        PluginPackage(
            id: id,
            name: name,
            icon: "chevron.left.forwardslash.chevron.right",
            description: "A plugin whose only component is a skill",
            author: "Tests",
            category: "Tests",
            tags: [],
            version: "1.0.0",
            skills: [PluginSkill(
                name: "\(name) Agent",
                icon: "sparkles",
                description: "Skill",
                allowedTools: ["Read"],
                disallowedTools: [],
                customTools: [],
                behaviorInstructions: "Help.",
                environmentKeys: [],
                environmentValues: []
            )],
            connectors: [],
            localTools: [],
            templates: []
        )
    }

    @Test("An enabled plugin with no Skill, Connector or Tool row of its own is listed")
    func skillOnlyPluginIsListed() throws {
        let github = Self.skillOnlyPackage(id: "github-workflow", name: "GitHub")
        let other = Self.skillOnlyPackage(id: "other-workflow", name: "Other")
        let workspace = try Self.makeWorkspace(enabled: [github.id])
        // This plugin saves none of these rows.
        #expect(workspace.skills.isEmpty && workspace.connectors.isEmpty && workspace.localTools.isEmpty)

        let rows = Self.rows(of: workspace, catalog: [github, other])
        #expect(rows.map(\.id) == [github.id])
        #expect(rows.first?.name == "GitHub")
        #expect(rows.first?.summary == "1 skill")
    }

    @Test("A workspace's own skill is listed, its universal skills and their restored copies are not")
    func ownSkillListedUniversalSkillsNot() throws {
        let workspace = try Self.makeWorkspace(enabled: [])
        for name in ["Read-Only", "Safe Bash", "Test Runner", "Read-Only (Restored)", "Local Analyst"] {
            Skill(name: name, allowedTools: ["Read"]).workspace = workspace
        }

        let rows = Self.rows(of: workspace, catalog: [])

        #expect(rows.map(\.name) == ["Local Analyst"])
    }

    @Test("An enabled plugin whose package left the catalog still counts beside the listed rows")
    func unlistedEnabledPluginCounts() throws {
        let github = Self.skillOnlyPackage(id: "github-workflow", name: "GitHub")
        let workspace = try Self.makeWorkspace(enabled: [github.id, "removed-workflow"])

        let rows = Self.rows(of: workspace, catalog: [github])

        #expect(rows.map(\.id) == [github.id])
        #expect(WorkspaceHomeCapabilityRow.unlistedEnabledCount(enabledIDs: workspace.enabledCapabilityIDs, rows: rows) == 1)
        #expect(WorkspaceHomeCapabilityRow.unlistedEnabledCount(enabledIDs: [github.id], rows: rows) == 0)
    }

    @Test("Rows are ordered by name and drop the restored suffix")
    func rowsAreOrderedByDisplayName() throws {
        let zeta = Self.skillOnlyPackage(id: "zeta-workflow", name: "Zeta")
        let alpha = Self.skillOnlyPackage(id: "alpha-workflow", name: "Alpha (Restored)")
        let workspace = try Self.makeWorkspace(enabled: [zeta.id, alpha.id])

        let rows = Self.rows(of: workspace, catalog: [zeta, alpha])

        #expect(rows.map(\.name) == ["Alpha", "Zeta"])
    }
}
