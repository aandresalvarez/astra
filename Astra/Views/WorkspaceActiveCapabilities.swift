import Foundation
import ASTRACore
import ASTRAModels

/// The capabilities a workspace has on, as every screen that lists them must
/// show them.
///
/// A capability is a catalog package (or a standalone skill shown as one),
/// listed when its activation says it is on. Reading the workspace's own
/// Skill, Connector and LocalTool rows instead misses a plugin that saves no
/// such row, such as GitHub, whose only component is a skill.
enum WorkspaceActiveCapabilities {
    /// The enabled packages, in the catalog inventory's order. Callers sort.
    static func entries(
        workspace: Workspace,
        capabilities: WorkspaceCapabilities,
        catalogPackages: [PluginPackage],
        policyContext: CapabilityCatalogPolicyContext?
    ) -> [PluginPackage] {
        let index = CapabilityRailWorkspaceResourceIndex(workspace: workspace, capabilities: capabilities)
        return CapabilityCatalogInventory.packages(
            catalogPackages: catalogPackages,
            capabilities: capabilities,
            policyContext: policyContext
        )
        .filter { CapabilityRailPackageSnapshotState(package: $0, index: index).isEnabled }
    }

    static func displayName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.localizedCaseInsensitiveCompare("New Skill") == .orderedSame {
            return "Untitled Capability"
        }
        return trimmed
            .replacingOccurrences(of: " (Restored)", with: "")
            .replacingOccurrences(of: "(Restored)", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A capability that is on, as the number in the header and the Overview need it.
struct WorkspaceHomeCapabilityRow: Equatable, Identifiable {
    let id: String
    let name: String
    let icon: String
    let summary: String

    /// The enabled plugins `rows` does not show, such as one whose package
    /// left the catalog. They count as active: the activation says so.
    static func unlistedEnabledCount(enabledIDs: [String], rows: [WorkspaceHomeCapabilityRow]) -> Int {
        Set(enabledIDs).subtracting(rows.map(\.id)).count
    }

    /// The plugins that are on in `workspace` and have no row.
    static func unlistedEnabledCount(in workspace: Workspace, rows: [WorkspaceHomeCapabilityRow]) -> Int {
        unlistedEnabledCount(enabledIDs: WorkspaceCapabilityActivation.enabledPluginIDs(of: workspace), rows: rows)
    }
}
