import Foundation
import SwiftData
import ASTRAModels

/// Releases a graph of never-inserted models.
///
/// SwiftData fills the inverse of every relationship set between two
/// never-inserted models, and each one then holds the other: a projected
/// skill and its tool, a preview task and its event. Nothing else ever frees
/// such a pair, so whoever owns the graph releases it once nothing reads it
/// any more (`DetachedLaunchProjection`, `ComposerTaskProjection`).
///
/// Every reachable node is collected first, then inverse collections are
/// cleared in bulk, then the to-one links. Identity is object identity, not
/// the UUID copied from saved rows.
@MainActor
enum UnmanagedGraphRelease {
    enum StoredNodes {
        /// A launch copy has no edge to a stored row. Meeting one means the
        /// graph is not what it should be, and nothing is changed: memory
        /// cleanup must never turn into a persistence mutation.
        case abort
        /// A composer projection keeps its stored workspace: a stored row is
        /// not visited, and no edge to one is written.
        case skip
    }

    static func release(_ roots: [any PersistentModel], storedNodes: StoredNodes) {
        let skip = storedNodes == .skip
        var nodes: [any PersistentModel] = []
        var seen: Set<ObjectIdentifier> = []
        func add(_ node: (any PersistentModel)?) {
            guard let node, seen.insert(ObjectIdentifier(node)).inserted else { return }
            nodes.append(node)
        }
        roots.forEach { add($0) }
        var index = 0
        while index < nodes.count {
            let node = nodes[index]
            guard node.modelContext == nil else {
                guard skip else { return }
                nodes.remove(at: index)
                continue
            }
            switch node {
            case let task as AgentTask:
                add(task.workspace)
                task.events.forEach { add($0) }; task.runs.forEach { add($0) }
                task.artifacts.forEach { add($0) }; task.skills.forEach { add($0) }
            case let event as TaskEvent: add(event.task); add(event.run)
            case let run as TaskRun: add(run.task)
            case let artifact as Artifact: add(artifact.task)
            case let workspace as Workspace:
                // These are not part of a detached projection.
                guard skip || (workspace.templates.isEmpty && workspace.schedules.isEmpty) else { return }
                workspace.tasks.forEach { add($0) }; workspace.skills.forEach { add($0) }
                workspace.connectors.forEach { add($0) }; workspace.localTools.forEach { add($0) }
                workspace.pluginActivations.forEach { add($0) }
            case let skill as Skill:
                add(skill.workspace); skill.tasks.forEach { add($0) }
                skill.connectors.forEach { add($0) }; skill.localTools.forEach { add($0) }
            case let connector as Connector:
                add(connector.workspace); add(connector.skill); connector.accountBindings.forEach { add($0) }
            case let tool as LocalTool: add(tool.workspace); add(tool.skill)
            case let activation as PluginActivation:
                add(activation.workspace); activation.bindings.forEach { add($0) }
            case let binding as AccountBinding: add(binding.activation); add(binding.account)
            default:
                guard skip else { return }
                nodes.remove(at: index)
                continue
            }
            index += 1
        }
        // With `.skip`, a list or link that reaches a stored row is left as
        // it is: writing it would update that row's inverse.
        func unmanaged(_ list: [some PersistentModel]) -> Bool {
            !skip || list.allSatisfy { $0.modelContext == nil }
        }
        func unmanaged(_ link: (some PersistentModel)?) -> Bool {
            !skip || link?.modelContext == nil
        }
        // Clear inverse collections in bulk before individual links. Removing
        // events one at a time from a long relationship can become quadratic.
        for node in nodes {
            switch node {
            case let task as AgentTask:
                // A never-inserted task's history and files are never
                // inserted either: joining a stored row would insert it.
                task.events = []; task.artifacts = []
                if unmanaged(task.runs) { task.runs = [] }
                if unmanaged(task.skills) { task.skills = [] }
            case let workspace as Workspace:
                if unmanaged(workspace.tasks) { workspace.tasks = [] }
                if unmanaged(workspace.skills) { workspace.skills = [] }
                if unmanaged(workspace.connectors) { workspace.connectors = [] }
                if unmanaged(workspace.localTools) { workspace.localTools = [] }
                if unmanaged(workspace.pluginActivations) { workspace.pluginActivations = [] }
            case let skill as Skill:
                if unmanaged(skill.tasks) { skill.tasks = [] }
                if unmanaged(skill.connectors) { skill.connectors = [] }
                if unmanaged(skill.localTools) { skill.localTools = [] }
            case let connector as Connector:
                if unmanaged(connector.accountBindings) { connector.accountBindings = [] }
            case let activation as PluginActivation:
                if unmanaged(activation.bindings) { activation.bindings = [] }
            default: break
            }
        }
        for node in nodes {
            switch node {
            case let task as AgentTask:
                if unmanaged(task.workspace) { task.workspace = nil }
            case let event as TaskEvent:
                if unmanaged(event.task) { event.task = nil }
                if unmanaged(event.run) { event.run = nil }
            case let run as TaskRun:
                if unmanaged(run.task) { run.task = nil }
            case let artifact as Artifact:
                if unmanaged(artifact.task) { artifact.task = nil }
            case let skill as Skill:
                if unmanaged(skill.workspace) { skill.workspace = nil }
            case let connector as Connector:
                if unmanaged(connector.workspace) { connector.workspace = nil }
                if unmanaged(connector.skill) { connector.skill = nil }
            case let tool as LocalTool:
                if unmanaged(tool.workspace) { tool.workspace = nil }
                if unmanaged(tool.skill) { tool.skill = nil }
            case let activation as PluginActivation:
                if unmanaged(activation.workspace) { activation.workspace = nil }
            case let binding as AccountBinding:
                if unmanaged(binding.activation) { binding.activation = nil }
                if unmanaged(binding.account) { binding.account = nil }
            default: break
            }
        }
    }

    /// Releases `task`'s own graph and what capability resolutions built for
    /// it (`UnmanagedResolutionGraphs`). For a never-inserted task whose
    /// owner is done with it: nothing may read the graph afterwards.
    static func release(_ task: AgentTask) {
        guard task.modelContext == nil else { return }
        release([task as any PersistentModel] + UnmanagedResolutionGraphs.take(ownedBy: task), storedNodes: .skip)
    }
}

/// Never-inserted models a capability resolution built for a never-inserted
/// task (a launch copy, a composer preview): its plugins' projected skills
/// and tools and the account copies wired to them. They reach callers only
/// through that resolution's results, so they are released with the task's
/// own graph, by the task's owner (`UnmanagedGraphRelease.release(_:)`). A
/// stored task's resolutions are not recorded.
enum UnmanagedResolutionGraphs {
    private final class Entry {
        weak var owner: AgentTask?
        var nodes: [any PersistentModel]
        init(owner: AgentTask, nodes: [any PersistentModel]) {
            self.owner = owner
            self.nodes = nodes
        }
    }

    private final class Storage: @unchecked Sendable {
        let lock = NSLock()
        var entries: [Entry] = []
    }

    private static let storage = Storage()

    static func adopt(_ nodes: [any PersistentModel], by task: AgentTask) {
        guard task.modelContext == nil else { return }
        let unmanaged = nodes.filter { $0.modelContext == nil }
        guard !unmanaged.isEmpty else { return }
        storage.lock.lock()
        defer { storage.lock.unlock() }
        // A task gone without its owner releasing it leaves its graph as it
        // was before this registry existed.
        storage.entries.removeAll { $0.owner == nil }
        if let entry = storage.entries.first(where: { $0.owner === task }) {
            entry.nodes += unmanaged
        } else {
            storage.entries.append(Entry(owner: task, nodes: unmanaged))
        }
    }

    static func take(ownedBy task: AgentTask) -> [any PersistentModel] {
        storage.lock.lock()
        defer { storage.lock.unlock() }
        let taken = storage.entries.filter { $0.owner === task }.flatMap(\.nodes)
        storage.entries.removeAll { $0.owner == nil || $0.owner === task }
        return taken
    }

    /// For tests: whether anything is recorded for `task`.
    static func holdsNodes(ownedBy task: AgentTask) -> Bool {
        storage.lock.lock()
        defer { storage.lock.unlock() }
        return storage.entries.contains { $0.owner === task && !$0.nodes.isEmpty }
    }
}
