import Foundation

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
        let owned = Set(workspace.connectors.map(\.id))
        return attached.filter { $0.isGlobal ? enabled.contains($0.id.uuidString) : owned.contains($0.id) }
    }

    public static func tools(of skill: Skill, in workspace: Workspace) -> [LocalTool] {
        let attached = skill.localTools.filter { !$0.isDeleted }
        guard attached.contains(where: { !$0.isGlobal }) else { return attached }
        let owned = Set(workspace.localTools.map(\.id))
        // Only a tool no workspace of this one owns still asks for its owner,
        // to tell an unowned tool (visible) from another workspace's.
        return attached.filter { $0.isGlobal || owned.contains($0.id) || $0.workspace == nil }
    }
}
