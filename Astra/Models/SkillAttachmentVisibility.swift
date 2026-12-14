import Foundation
import SwiftData

/// Read-only attachment scope shared by runtime projection and workspace mirrors.
///
/// A row's owner is read through `workspace.connectors`/`localTools`, never
/// through the row's own `workspace`. Callers such as the mirror export read
/// those lists too, and a temporary context that faults both directions of
/// one relationship pair is retained, with its container and every row it
/// read, for the rest of the process.
public enum SkillAttachmentVisibility {
    public static func connectors(of skill: Skill, in workspace: Workspace) -> [Connector] {
        let enabled = Set(WorkspaceCapabilityActivation.state(of: workspace).globalConnectorIDs)
        let attached = skill.connectors.filter { !$0.isDeleted }
        guard attached.contains(where: { !$0.isGlobal }) else {
            return attached.filter { enabled.contains($0.id.uuidString) }
        }
        // Rows, not their portable `id`s: a recovered copy can share an id.
        let owned = Set(workspace.connectors.map(\.persistentModelID))
        return attached.filter { $0.isGlobal ? enabled.contains($0.id.uuidString) : owned.contains($0.persistentModelID) }
    }

    public static func tools(of skill: Skill, in workspace: Workspace) -> [LocalTool] {
        let attached = skill.localTools.filter { !$0.isDeleted }
        guard attached.contains(where: { !$0.isGlobal }) else { return attached }
        let owned = Set(workspace.localTools.map(\.persistentModelID))
        let foreign = attached.filter { !$0.isGlobal && !owned.contains($0.persistentModelID) }
        guard !foreign.isEmpty else { return attached }
        // A tool this workspace does not own is visible only when no
        // workspace owns it. Another workspace's tool is common in a shared
        // skill, and the export of every workspace in one context reads that
        // workspace's `localTools`, so the owner is found from that side too.
        let unowned = unownedToolIDs(foreign, of: skill)
        return attached.filter {
            $0.isGlobal || owned.contains($0.persistentModelID) || unowned.contains($0.persistentModelID)
        }
    }

    /// Which of `tools` no workspace owns, read through every saved
    /// workspace's `localTools` instead of each tool's `workspace`.
    /// A graph without a context, or one with unsaved edits, has no temporary
    /// context to retain and may hold owners not yet in the lists, so it
    /// still reads each tool's own owner.
    private static func unownedToolIDs(_ tools: [LocalTool], of skill: Skill) -> Set<PersistentIdentifier> {
        let fromInverse = { Set(tools.filter { $0.workspace == nil }.map(\.persistentModelID)) }
        guard let context = skill.modelContext, !context.hasChanges,
              let workspaces = try? context.fetch(FetchDescriptor<Workspace>()) else { return fromInverse() }
        let ownedAnywhere = Set(workspaces.flatMap { $0.localTools.map(\.persistentModelID) })
        return Set(tools.map(\.persistentModelID)).subtracting(ownedAnywhere)
    }
}
