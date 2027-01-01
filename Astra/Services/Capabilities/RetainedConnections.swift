import Foundation
import SwiftData
import ASTRAModels

/// What Remove keeps of a plugin's connections, so that adding it back finds
/// them as they were. `WorkspaceCapabilityActivation.retire` keeps the
/// workspace's own accounts the plugin created. This adds the others it used
/// here (shared ones, and ones it did not create) and which were switched off.
///
/// They go into the same record, `retainedAccounts`, with a note after the
/// component (`componentID#OFF`). No definition declares a component of that
/// name, so whoever reads the record without knowing the notes skips them.
///
/// An entry of its own, under a plugin ID no plugin has, names the accounts
/// that are switched off here while no plugin here binds them.
enum RetainedConnections {
    struct Connection {
        let componentID: String
        let account: Connector
        let isDefault: Bool
        let isOff: Bool
        /// Whether the plugin created the account. Add stamps only those: a
        /// stamp limits an account to the fields its creator declares.
        let isCreatedByPlugin: Bool
    }

    private enum Note: String {
        case off = "OFF"
        /// Bound to the plugin, which did not create it.
        case joined = "JOINED"
    }

    /// Call after `retire`, while the plugin still binds its accounts and
    /// they still say who created them. `source` is `retire`'s, and
    /// `switchedOff` the accounts that will be set aside.
    static func record(_ activation: PluginActivation, source: String?, switchedOff: Set<UUID>, in workspace: Workspace) {
        let off = ConnectionSwitch.offAccountIDs(in: workspace)
        var records = records(of: workspace)
        var kept = records.first { $0.pluginID == activation.pluginID }?.retainedAccounts ?? []
        let before = kept
        for binding in activation.bindings where !binding.isDeleted {
            guard let account = binding.account, !account.isDeleted,
                  account.isGlobal || switchedOff.contains(account.id) else { continue }
            let id = account.id.uuidString
            if !kept.contains(where: { $0.componentID == binding.componentID && $0.accountID == id }) {
                let isCreatedByPlugin = account.originPackageID == activation.pluginID
                kept.append(entry(binding.componentID, isCreatedByPlugin ? nil : .joined, id, isDefault: binding.isDefault))
            }
            // Not the last one: it comes back on with its capability.
            if off.contains(account.id) { kept.append(entry(binding.componentID, .off, id, isDefault: false)) }
        }
        guard kept != before else { return }
        if let index = records.firstIndex(where: { $0.pluginID == activation.pluginID }) {
            records[index].retainedAccounts = kept
        } else {
            var record = RetiredPluginActivation(activation)
            record.source = source
            record.retainedAccounts = kept
            records.append(record)
        }
        WorkspaceCapabilityActivation.applyFrozenRetired(records, to: workspace)
    }

    /// The connections Remove kept for `pluginID` that still exist, for Add
    /// to bind again: none unless the copy being added comes from the
    /// removed one's source. One this workspace turned on by itself since
    /// then (its shared list) is on.
    static func connections(
        of pluginID: String, in workspace: Workspace, addingFrom source: String?, modelContext: ModelContext
    ) throws -> [Connection] {
        guard let record = records(of: workspace).first(where: { $0.pluginID == pluginID }),
              let kept = record.retainedAccounts, !kept.isEmpty, place(record.source) == place(source) else { return [] }
        let ids = Array(Set(kept.compactMap { UUID(uuidString: $0.accountID) }))
        let shared = try modelContext.fetch(FetchDescriptor<Connector>(predicate: #Predicate {
            ids.contains($0.id) && $0.isGlobal == true
        }))
        let accounts = Dictionary((workspace.connectors + shared).filter { !$0.isDeleted }.map { ($0.id.uuidString, $0) },
                                  uniquingKeysWith: { own, _ in own })
        let listed = Set(WorkspaceCapabilityActivation.state(of: workspace).globalConnectorIDs)
        return kept.compactMap { entry in
            let (componentID, note) = parse(entry.componentID)
            guard note != .off, let account = accounts[entry.accountID] else { return nil }
            let isOff = kept.contains { $0.accountID == entry.accountID && parse($0.componentID) == (componentID, .off) }
            return Connection(componentID: componentID, account: account, isDefault: entry.isDefault,
                              isOff: isOff && !listed.contains(entry.accountID), isCreatedByPlugin: note == nil)
        }
    }

    // MARK: - Off with no plugin that binds it

    private static let unboundID = "astra.switched-off-connections"

    /// The accounts switched off in `workspace` when no plugin there bound
    /// them: one its shared list named, or one its plugin let go of.
    static func unboundOffIDs(in workspace: Workspace) -> Set<UUID> {
        guard workspace.retiredPluginActivationsJSON?.contains(unboundID) == true else { return [] }
        let kept = records(of: workspace).first { $0.pluginID == unboundID }?.retainedAccounts ?? []
        return Set(kept.compactMap { UUID(uuidString: $0.accountID) })
    }

    static func setUnboundOff(_ off: Bool, _ ids: Set<UUID>, in workspace: Workspace) {
        let before = unboundOffIDs(in: workspace)
        let after = off ? before.union(ids) : before.subtracting(ids)
        guard after != before else { return }
        var records = records(of: workspace).filter { $0.pluginID != unboundID }
        if !after.isEmpty {
            var record = RetiredPluginActivation(pluginID: unboundID, namespaceSeed: "", overriddenComponentIDs: [], overridingRowIDs: [])
            record.retainedAccounts = after.map(\.uuidString).sorted().map { entry("", .off, $0, isDefault: false) }
            records.append(record)
        }
        WorkspaceCapabilityActivation.applyFrozenRetired(records, to: workspace)
    }

    // MARK: - Private

    /// The workspace's whole record. `retiredActivations(of:)` leaves out
    /// entries that only hold recovery evidence, which must not be lost here.
    private static func records(of workspace: Workspace) -> [RetiredPluginActivation] {
        let json = Data((workspace.retiredPluginActivationsJSON ?? "").utf8)
        return (try? JSONDecoder().decode([RetiredPluginActivation].self, from: json)) ?? []
    }

    private static func entry(
        _ componentID: String, _ note: Note?, _ accountID: String, isDefault: Bool
    ) -> RetiredPluginActivation.RetainedAccount {
        // The type has no initializer outside its module. The first one gives
        // a value whose fields can be set.
        var entry = blank
        entry.componentID = note.map { PluginActivation.settingKey(componentID: componentID, key: $0.rawValue) } ?? componentID
        entry.accountID = accountID
        entry.isDefault = isDefault
        return entry
    }

    private static let blank: RetiredPluginActivation.RetainedAccount = {
        let json = Data(#"{"componentID":"","accountID":"","isDefault":false}"#.utf8)
        guard let blank = try? JSONDecoder().decode(RetiredPluginActivation.RetainedAccount.self, from: json) else {
            preconditionFailure("The fields of RetainedAccount changed")
        }
        return blank
    }()

    private static func parse(_ name: String) -> (componentID: String, note: Note?) {
        guard let hash = name.lastIndex(of: "#"), let note = Note(rawValue: String(name[name.index(after: hash)...])) else { return (name, nil) }
        return (String(name[..<hash]), note)
    }

    /// A local copy is recorded as nil or as "local".
    private static func place(_ source: String?) -> String? {
        source == "local" || source?.isEmpty == true ? nil : source
    }
}
