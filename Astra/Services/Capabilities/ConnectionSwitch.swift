import Foundation
import SwiftData
import ASTRAModels

/// What a workspace says about ONE of its connections: that it is off here,
/// and which projects its tasks look at first.
///
/// Both are settings of the plugin's activation (`componentID#KEY`), next to
/// the binding they are about, so they travel with it: into the workspace's
/// mirror, a launch record, a rename of the component. The key names the
/// account; its words match none of the patterns that make a setting a secret.
///
/// A workspace read back from a chosen file has the same bindings with new
/// account IDs, and the import writes those into the keys
/// (`WorkspaceConfigManager.importedSettings`). An off mark also keeps the date
/// of the binding: one whose account is still not bound finds its binding by
/// that date. Two that match are both off: a switch that is off may never come
/// back on by a guess.
///
/// A mark in any activation of a workspace turns the connection off in the
/// whole workspace, because an account two plugins bind reaches a run once.
/// Without a mark, everything is as it was before there were marks.
///
/// The last connection that is on takes its capability off with it, and is
/// the one that comes back with it. Its mark says "last" after the date: it
/// counts only while the capability is off, and only for a run that waits
/// (`switchedOffAccountIDs`), so whatever turns the capability on again
/// brings the connection back.
enum ConnectionSwitch {
    static let offPrefix = "ASTRA_CONNECTION_OFF_"
    static let projectsPrefix = "ASTRA_CONNECTION_PROJECTS_"
    private static let lastSuffix = " last"

    fileprivate struct Mark {
        let settingKey: String
        let componentID: String
        let accountID: UUID
        let boundAt: TimeInterval?
        let isLast: Bool
    }

    // MARK: - Off

    /// The accounts bound in `workspace` that are switched off there.
    static func offAccountIDs(in workspace: Workspace) -> Set<UUID> {
        WorkspaceCapabilityActivation.activations(of: workspace).reduce(into: Set<UUID>()) { off, activation in
            off.formUnion(offAccountIDs(on: activation))
        }
    }

    static func isOff(_ accountID: UUID, in workspace: Workspace) -> Bool {
        offAccountIDs(in: workspace).contains(accountID)
    }

    /// The accounts a person switched off in `workspace` ONE BY ONE: the only
    /// ones that a run which waits, or a write that waits for approval, loses.
    /// A capability turned off as a whole, or a shared account taken off the
    /// workspace's list, is not such a word: a request keeps what it had when
    /// it was sent.
    ///
    /// More than `offAccountIDs(in:)`: the last one of a capability, and one
    /// that no plugin binds here (`RetainedConnections.unboundOffIDs`).
    /// Neither says anything while the account is on by any other switch.
    static func switchedOffAccountIDs(in workspace: Workspace) -> Set<UUID> {
        let off = offAccountIDs(in: workspace)
        let others = WorkspaceCapabilityActivation.activations(of: workspace)
            .reduce(into: RetainedConnections.unboundOffIDs(in: workspace)) { $0.formUnion(lastAccountIDs(on: $1)) }
        guard !others.isEmpty else { return off }
        return off.union(others.subtracting(onAccountIDs(in: workspace)))
    }

    /// The accounts a task of `workspace` can get now, by the rules of
    /// `TaskCapabilityResolver.allConnectors`: bound by a plugin that is on,
    /// on the workspace's shared list, or its own and no plugin's. Not one
    /// that is switched off.
    static func onAccountIDs(in workspace: Workspace) -> Set<UUID> {
        let activations = WorkspaceCapabilityActivation.activations(of: workspace)
        let bound = Set(activations.flatMap(boundAccountIDs(on:)))
        let listed = WorkspaceCapabilityActivation.state(of: workspace).globalConnectorIDs.compactMap(UUID.init(uuidString:))
        let own = workspace.connectors.filter {
            !$0.isGlobal && !bound.contains($0.id) && !WorkspaceCapabilities.isPluginAccount($0)
        }.map(\.id)
        return Set(activations.filter(\.isEnabled).flatMap(boundAccountIDs(on:)))
            .union(listed).union(own).subtracting(offAccountIDs(in: workspace))
    }

    /// The accounts of `onAccountIDs(in:)`, the one a run uses when it names
    /// none first. What a screen offers as usable comes from here and never
    /// from `workspace.connectors`: that list keeps the accounts that are
    /// off, and has none of the shared ones the workspace uses.
    ///
    /// `listed`: the rows its shared list names, from a caller that has
    /// them. Without them they are fetched, all at once.
    static func onAccounts(in workspace: Workspace, listed: [Connector]? = nil) -> [Connector] {
        let on = onAccountIDs(in: workspace)
        guard !on.isEmpty else { return [] }
        let bound = WorkspaceCapabilityActivation.activations(of: workspace).flatMap(\.bindings).filter { !$0.isDeleted }
            .sorted { $0.isDefault == $1.isDefault ? $0.createdAt < $1.createdAt : $0.isDefault }
            .compactMap(\.account)
        var seen = Set<UUID>()
        let accounts = (bound + workspace.connectors + (listed ?? [])).filter {
            !$0.isDeleted && on.contains($0.id) && seen.insert($0.id).inserted
        }
        let others = Array(on.subtracting(seen))
        guard listed == nil, !others.isEmpty, let context = workspace.modelContext else { return accounts }
        let rows = (try? context.fetch(FetchDescriptor<Connector>(predicate: #Predicate { others.contains($0.id) }))) ?? []
        return accounts + rows.filter { !$0.isDeleted }
    }

    /// The account a run uses when it names none, for each service: the
    /// person's choice, or the oldest that is on while that one is off
    /// (`PluginRuntimeProjection` elects it the same way).
    static func defaultAccountIDs(in workspace: Workspace) -> Set<UUID> {
        let off = offAccountIDs(in: workspace)
        let bindings = WorkspaceCapabilityActivation.activations(of: workspace).filter(\.isEnabled).flatMap(\.bindings)
            .filter { binding in !binding.isDeleted && binding.account.map { !off.contains($0.id) } == true }
        return Dictionary(grouping: bindings) {
            ($0.account?.serviceType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }.values.reduce(into: Set<UUID>()) { defaults, group in
            let chosen = group.filter(\.isDefault).compactMap { $0.account?.id }
            let oldest = group.min { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }?.account?.id
            defaults.formUnion(chosen.isEmpty ? [oldest].compactMap { $0 } : chosen)
        }
    }

    static func boundAccountIDs(on activation: PluginActivation) -> Set<UUID> {
        Set(activation.bindings.filter { !$0.isDeleted }.compactMap { $0.account?.id })
    }

    /// Whether every account bound to the component is switched off. False
    /// for a component without any: that one still needs an account.
    static func isWhollyOff(componentID: String, on activation: PluginActivation, off: Set<UUID>) -> Bool {
        guard !off.isEmpty else { return false }
        let bound = activation.bindings.filter { !$0.isDeleted && $0.componentID == componentID }.compactMap { $0.account?.id }
        return !bound.isEmpty && bound.allSatisfy(off.contains)
    }

    /// Switches one account off, or on again, in every activation of
    /// `workspace` that binds it. Off with none that does, the workspace
    /// keeps it by itself.
    static func setOff(_ off: Bool, accountID: UUID, in workspace: Workspace) {
        let activations = WorkspaceCapabilityActivation.activations(of: workspace)
        for activation in activations { setOff(off, accountID: accountID, on: activation) }
        RetainedConnections.setUnboundOff(off && !activations.contains { boundAccountIDs(on: $0).contains(accountID) },
                                          [accountID], in: workspace)
    }

    /// `asLast`: it is off because its capability goes off with it.
    static func setOff(_ off: Bool, accountID: UUID, on activation: PluginActivation, asLast: Bool = false) {
        let marks = offMarks(on: activation)
        let binds = boundAccountIDs(on: activation).contains(accountID)
        guard off ? binds : !marks.isEmpty else { return }
        // A mark found by its date is written again under the account it
        // means, so taking one away never takes another one's with it.
        let bindings = activation.bindings.filter { !$0.isDeleted }
        let wasOff = bindings.filter { isOff($0, marks: marks.filter { !$0.isLast }, bindings: bindings) }
        // With the capability on, a "last" mark has nothing more to say.
        let wasLast = activation.isEnabled ? [] : bindings.filter { isOff($0, marks: marks.filter(\.isLast), bindings: bindings) }
        let adopted = marks.filter { mark in
            !bindings.contains { $0.componentID == mark.componentID && $0.account?.id == mark.accountID }
                && bindings.contains { mark.matchesDate(of: $0) }
        }
        for mark in marks where mark.accountID == accountID || (mark.isLast && activation.isEnabled)
            || adopted.contains(where: { $0.settingKey == mark.settingKey }) {
            WorkspaceCapabilityActivation.setConfigValue(nil, forKey: mark.settingKey, on: activation)
        }
        for binding in bindings {
            guard let id = binding.account?.id else { continue }
            let isKeptOff = wasOff.contains { $0 === binding }, isKeptLast = wasLast.contains { $0 === binding }
            guard id == accountID ? off : isKeptOff || isKeptLast else { continue }
            let isLast = id == accountID ? asLast : !isKeptOff
            WorkspaceCapabilityActivation.setConfigValue(
                String(binding.createdAt.timeIntervalSinceReferenceDate) + (isLast ? lastSuffix : ""),
                forKey: PluginActivation.settingKey(componentID: binding.componentID, key: offPrefix + id.uuidString),
                on: activation
            )
        }
    }

    /// Drops what `activation` says about an account it is letting go of.
    static func forget(_ accountID: UUID, on activation: PluginActivation) {
        setOff(false, accountID: accountID, on: activation)
        setProjects("", of: accountID, on: activation)
    }

    /// Whether `accountID` is the last connection of `activation`, which it
    /// took off with it.
    static func isLast(_ accountID: UUID, on activation: PluginActivation) -> Bool {
        lastAccountIDs(on: activation).contains(accountID)
    }

    /// Drops the marks an account that is on again left behind. Call where
    /// another switch, of a capability or of the shared list, turns things on
    /// or off: what goes off next went off by that switch.
    static func dropSpentMarks(in workspace: Workspace) {
        for activation in WorkspaceCapabilityActivation.activations(of: workspace) where activation.isEnabled {
            for mark in offMarks(on: activation) where mark.isLast {
                WorkspaceCapabilityActivation.setConfigValue(nil, forKey: mark.settingKey, on: activation)
            }
        }
        let unbound = RetainedConnections.unboundOffIDs(in: workspace)
        guard !unbound.isEmpty else { return }
        RetainedConnections.setUnboundOff(false, unbound.intersection(onAccountIDs(in: workspace)), in: workspace)
    }

    private static func offAccountIDs(on activation: PluginActivation) -> Set<UUID> {
        accountIDs(on: activation, marks: offMarks(on: activation).filter { !$0.isLast })
    }

    private static func lastAccountIDs(on activation: PluginActivation) -> Set<UUID> {
        activation.isEnabled ? [] : accountIDs(on: activation, marks: offMarks(on: activation).filter(\.isLast))
    }

    private static func accountIDs(on activation: PluginActivation, marks: [Mark]) -> Set<UUID> {
        guard !marks.isEmpty else { return [] }
        let bindings = activation.bindings.filter { !$0.isDeleted }
        return Set(bindings.filter { isOff($0, marks: marks, bindings: bindings) }.compactMap { $0.account?.id })
    }

    private static func isOff(_ binding: AccountBinding, marks: [Mark], bindings: [AccountBinding]) -> Bool {
        guard let id = binding.account?.id else { return false }
        return marks.contains { mark in
            guard mark.componentID == binding.componentID else { return false }
            if mark.accountID == id { return true }
            let isPresent = bindings.contains { $0.componentID == mark.componentID && $0.account?.id == mark.accountID }
            return !isPresent && mark.matchesDate(of: binding)
        }
    }

    private static func offMarks(on activation: PluginActivation) -> [Mark] {
        activation.configKeys.enumerated().compactMap { index, settingKey in
            guard let (componentID, accountID) = parse(settingKey, prefix: offPrefix) else { return nil }
            let value = index < activation.configValues.count ? activation.configValues[index] : ""
            let isLast = value.hasSuffix(lastSuffix)
            return Mark(settingKey: settingKey, componentID: componentID, accountID: accountID,
                        boundAt: TimeInterval(isLast ? String(value.dropLast(lastSuffix.count)) : value), isLast: isLast)
        }
    }

    // MARK: - Projects

    /// The projects setting of `serviceType`'s accounts a workspace may lay
    /// its own over. Only Jira has one today.
    static func projectsKey(forService serviceType: String) -> String? {
        serviceType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "jira" ? "JIRA_PROJECTS" : nil
    }

    /// The projects `activation`'s workspace gave the account; empty when it
    /// uses the account's own.
    static func projects(of accountID: UUID, on activation: PluginActivation) -> String {
        for (index, settingKey) in activation.configKeys.enumerated() where index < activation.configValues.count {
            guard let (_, id) = parse(settingKey, prefix: projectsPrefix), id == accountID else { continue }
            let value = activation.configValues[index]
            if !value.isEmpty { return value }
        }
        return ""
    }

    static func setProjects(_ projects: String, of accountID: UUID, on activation: PluginActivation) {
        let value = projects.trimmingCharacters(in: .whitespacesAndNewlines)
        for binding in activation.bindings where !binding.isDeleted && binding.account?.id == accountID {
            WorkspaceCapabilityActivation.setConfigValue(
                value.isEmpty ? nil : value,
                forKey: PluginActivation.settingKey(componentID: binding.componentID, key: projectsPrefix + accountID.uuidString),
                on: activation
            )
        }
    }

    /// Lays the workspace's own projects over `copy`, the detached copy of an
    /// account a run gets. The stored account keeps its own.
    static func overlayProjects(on copy: Connector, in workspace: Workspace) {
        // An account that keeps this field with its keys has none to replace.
        guard let key = projectsKey(forService: copy.serviceType), let index = copy.configKeys.firstIndex(of: key) else { return }
        for activation in WorkspaceCapabilityActivation.activations(of: workspace) where activation.isEnabled {
            let projects = projects(of: copy.id, on: activation)
            guard !projects.isEmpty else { continue }
            var values = copy.configValues
            while values.count < copy.configKeys.count { values.append("") }
            values[index] = projects
            copy.configValues = values
            return
        }
    }

    // MARK: - When a plugin lets go of an account

    /// Sets the accounts of `componentIDs` aside that are switched off here.
    /// Call before those bindings go.
    static func setAsideOffAccounts(of activation: PluginActivation, componentIDs: Set<String>, in workspace: Workspace) {
        setAside(switchedOffAccountIDs(in: workspace), of: activation, componentIDs: componentIDs, in: workspace)
    }

    /// Keeps `off`, accounts that are switched off, out of this workspace when
    /// the plugin, or the component, that bound them goes away. A workspace's
    /// own account without a binding is the person's, and reaches every task;
    /// one the person had switched off must not come on that way. It becomes
    /// a shared account no workspace lists: still there, with its keys, and
    /// on nowhere until someone turns it on.
    ///
    /// Call before the bindings go. `componentIDs` nil means all of them.
    static func setAside(
        _ off: Set<UUID>, of activation: PluginActivation, componentIDs: Set<String>? = nil, in workspace: Workspace
    ) {
        guard !off.isEmpty else { return }
        for binding in activation.bindings where !binding.isDeleted {
            guard componentIDs?.contains(binding.componentID) ?? true,
                  let account = binding.account, off.contains(account.id) else { continue }
            let staysBound = WorkspaceCapabilityActivation.activations(of: workspace).contains { other in
                other.bindings.contains {
                    !$0.isDeleted && $0.account?.id == account.id
                        && !(other === activation && (componentIDs?.contains($0.componentID) ?? true))
                }
            }
            guard !staysBound else { continue }
            RetainedConnections.setUnboundOff(true, [account.id], in: workspace)
            // The owner is read from the workspace's list, never from the
            // account: a temporary context that reads both is never released.
            guard workspace.connectors.contains(where: { $0 === account }) else { continue }
            share(account)
            account.updatedAt = Date()
        }
    }

    /// Makes a workspace's own account a shared one. One that never had a
    /// key gets its private slot now, so it never looks like an account from
    /// before accounts had one.
    static func share(_ account: Connector) {
        if account.credentialNamespaceID == nil, account.credentialKeys.isEmpty { account.credentialNamespaceID = UUID() }
        account.isGlobal = true
        account.workspace = nil
    }

    // MARK: - Private

    private static func parse(_ settingKey: String, prefix: String) -> (componentID: String, accountID: UUID)? {
        guard let hash = settingKey.lastIndex(of: "#") else { return nil }
        let name = settingKey[settingKey.index(after: hash)...]
        guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))) else { return nil }
        return (String(settingKey[..<hash]), id)
    }
}

private extension ConnectionSwitch.Mark {
    /// The date went through a file as a number, so it is the same to the
    /// microsecond, not only close.
    func matchesDate(of binding: AccountBinding) -> Bool {
        guard let boundAt, binding.componentID == componentID else { return false }
        return abs(boundAt - binding.createdAt.timeIntervalSinceReferenceDate) < 0.000_001
    }
}
