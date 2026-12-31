import Foundation
import ASTRAModels

extension TaskExecutionLaunchSnapshotApplicator {
    nonisolated static func accountInventory(for task: AgentTask) -> TaskAccountInventorySnapshot {
        TaskAccountInventorySnapshot(connectors: TaskCapabilityResolver(task: task).resourceInventory.connectors,
                                     workspace: task.workspace)
    }

    /// Rebuild account references from the inventory accepted by submission.
    /// This applies only to an unmanaged launch graph. Legacy policies without
    /// this field keep their previous account projection contract.
    static func applyAccountInventory(
        _ inventory: TaskAccountInventorySnapshot?, to workspace: Workspace,
        skillsByID: [UUID: Skill]
    ) {
        guard let inventory, workspace.modelContext == nil else { return }
        let skills = Dictionary((Array(skillsByID.values) + workspace.skills).map { ($0.id, $0) },
                                uniquingKeysWith: { _, last in last })
        let existing = Dictionary((workspace.connectors + skills.values.flatMap(\.connectors)).map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        // Detach live relationships before wiring the accepted roles. Neither
        // late membership nor an edited parent may turn an attachment into a
        // standalone account (or remove a previously standalone account).
        for skill in skills.values { skill.connectors = [] }
        workspace.connectors = []
        for entry in inventory.entries {
            let parent = entry.skillID.flatMap { skills[$0] }
            // A projected plugin parent is reconstructed by its frozen
            // activation, rather than promoted into an authored standalone row.
            guard entry.skillID == nil || parent != nil || entry.account.isGlobal else { continue }
            let copy = existing[entry.account.id] ?? entry.account.makeAccount()
            entry.account.apply(to: copy)
            copy.skill = parent
            if let parent, !parent.connectors.contains(where: { $0.id == copy.id }) { parent.connectors.append(copy) }
            workspace.connectors.append(copy)
        }
        WorkspaceCapabilityActivation.mutate(workspace) { state in
            state.globalConnectorIDs = inventory.sharedConnectorIDs
        }
    }

    /// Takes the accounts a person switched off in `live`, one by one, out of
    /// `copy`, the launch workspace. Such a connection gives no access to a
    /// run that has not started, also one that was sent, or approved, while it
    /// was on: what a request froze says how its run is set up, not that it
    /// may still use an account the person took away since.
    ///
    /// Only those (`ConnectionSwitch.switchedOffAccountIDs`). A capability
    /// turned off as a whole, a shared account taken off the workspace's
    /// list, and a deleted account leave the run as it was submitted.
    ///
    /// A bound account stays bound and is marked off, so its component reads
    /// as switched off and not as one that lacks its account. Any other one
    /// leaves the copy. Skills, tools and definitions stay as submitted.
    static func withholdSwitchedOffAccounts(from copy: Workspace, live: Workspace, skills: [Skill]) {
        guard copy.modelContext == nil else { return }
        let switchedOff = ConnectionSwitch.switchedOffAccountIDs(in: live)
        guard !switchedOff.isEmpty else { return }
        let copiedSkills = skills + copy.skills
        let off = switchedOff.intersection(
            ConnectionSwitch.onAccountIDs(in: copy).union(copiedSkills.flatMap(\.connectors).map(\.id)))
        guard !off.isEmpty else { return }
        let bound = Set(WorkspaceCapabilityActivation.activations(of: copy).flatMap(ConnectionSwitch.boundAccountIDs(on:)))
        for id in off.intersection(bound) { ConnectionSwitch.setOff(true, accountID: id, in: copy) }
        let leaving = off.subtracting(bound)
        for skill in copiedSkills where skill.connectors.contains(where: { leaving.contains($0.id) }) {
            skill.connectors.removeAll { leaving.contains($0.id) }
        }
        copy.connectors.removeAll { leaving.contains($0.id) }
        WorkspaceCapabilityActivation.mutate(copy) { state in
            state.globalConnectorIDs.removeAll { UUID(uuidString: $0).map(off.contains) == true }
        }
    }
}
