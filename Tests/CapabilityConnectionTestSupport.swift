import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// One capability with one connector, a workspace that can use it, and a
/// private vault. The task resolver reads the same definition.
@MainActor
struct CapabilityConnectionFixture {
    let env: PluginAddCommitTests.Fixture
    let package: PluginPackage
    let service: CapabilityCatalogActionService
    let approvals: CapabilityApprovalStore
    var context: ModelContext { env.context }
    var workspace: Workspace { env.workspace }
    var component: String { CapabilityResourceOrigin.componentID(for: package.connectors[0]) }

    /// `shipped`: ASTRA's own Jira, whose projects are a plain setting. Any
    /// other definition keeps its settings with the keys.
    static func run(
        shipped: Bool = false, id: String = "jira-workflow", edit: (inout PluginPackage) -> Void = { _ in },
        _ body: (CapabilityConnectionFixture) throws -> Void
    ) throws {
        try AstraSecureKeychainTestSupport.withPrivateVault {
            let env = try PluginAddCommitTests.Fixture(installed: false)
            defer { env.disk.removeFiles() }
            var package = shipped ? try #require(PluginCatalog.builtInPackages.first { $0.id == id }) : definition(id: env.package.id)
            edit(&package)
            try env.disk.library.install(package)
            let accepted = package
            let fixture = CapabilityConnectionFixture(
                env: env, package: accepted,
                service: CapabilityCatalogActionService(library: env.disk.library, appVersion: SemanticVersion(1, 0, 0),
                    sourceStore: PluginSourceStore(root: env.disk.root.appendingPathComponent("Sources"))),
                approvals: CapabilityApprovalStore(directory: env.disk.root.appendingPathComponent("Approvals")))
            try CapabilityResolutionInputs.$pinned.withValue(CapabilityResolutionTestSupport.inputs(packages: [accepted])) {
                try body(fixture)
            }
        }
    }

    static func definition(id: String) -> PluginPackage {
        var package = PluginOperationsTests.package(version: "1.0.0")
        package.id = id
        package.skills = []; package.localTools = []; package.templates = []
        package.connectors = [PluginConnector(
            name: "Issues", serviceType: "jira", icon: "network", description: "Issues",
            baseURL: "https://yourcompany.example.com", authMethod: "basic",
            credentialHints: [.init(key: "JIRA_EMAIL", hint: "Email"), .init(key: "JIRA_API_TOKEN", hint: "Token")],
            configHints: [.init(key: "JIRA_PROJECTS", hint: "Projects", isList: true)], notes: ""
        )]
        return package
    }

    func draft(_ name: String, projects: String = "") -> CapabilityConnectionDraft {
        let host = name.lowercased().replacingOccurrences(of: " ", with: "-")
        return CapabilityConnectionDraft(name: name, address: "https://\(host).example.org",
            values: ["JIRA_EMAIL": "\(host)@example.org", "JIRA_API_TOKEN": "\(host)-token", "JIRA_PROJECTS": projects])
    }

    @discardableResult
    func add(_ name: String, projects: String = "", to target: Workspace? = nil) throws -> UUID {
        try service.addConnection(draft(name, projects: projects), of: package, component: component,
            in: target ?? workspace, modelContext: context, approvalStore: approvals)
    }

    func turn(_ connection: UUID, on: Bool, in target: Workspace? = nil) throws {
        try service.setConnection(connection, on: on, of: package, in: target ?? workspace, modelContext: context, approvalStore: approvals)
    }

    func addWorkspace(_ name: String) throws -> Workspace {
        let path = env.disk.root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let workspace = Workspace(name: name, primaryPath: path.path)
        context.insert(workspace)
        try context.save()
        return workspace
    }

    func account(_ id: UUID) throws -> Connector { try PluginOperations.account(id, in: context) }

    func activation(in target: Workspace? = nil) -> PluginActivation? {
        WorkspaceCapabilityActivation.activation(for: package.id, in: target ?? workspace)
    }

    func addTask(in target: Workspace? = nil) throws -> AgentTask {
        let task = AgentTask(title: "Read the issues", goal: "Read the open issues", workspace: target ?? workspace)
        context.insert(task)
        try context.save()
        return task
    }

    /// What a task of the workspace can get, by the resolver a run uses.
    func accounts(of task: AgentTask) -> Set<UUID> {
        Set(TaskCapabilityResolver(task: task).resourceInventory.connectors.map(\.id))
    }

    /// The same for a request that was sent: the copy its run works on.
    func acceptedAccounts(of task: AgentTask) throws -> Set<UUID> {
        accounts(of: try launch(try submit(task), of: task))
    }

    func submit(_ task: AgentTask) throws -> TaskTurnRequest {
        try request(try ExecutionRequestSubmissionService.submitInitial(for: task, into: context).get())
    }

    func request(_ submission: ExecutionRequestSubmissionService.Submission) throws -> TaskTurnRequest {
        let id = submission.requestID
        return try #require(try context.fetch(FetchDescriptor<TaskTurnRequest>(predicate: #Predicate { $0.id == id })).first)
    }

    /// The copy the run of `request` works on, made now.
    func launch(_ request: TaskTurnRequest, of task: AgentTask) throws -> AgentTask {
        let snapshot = try #require(TaskExecutionLaunchSnapshotApplicator.snapshot(request: request, from: task))
        let launch = TaskExecutionLaunchSnapshotApplicator.detachedTask(snapshot, from: task)
        TaskCapabilitySnapshotter.refreshForFreshRun(task: launch)
        return launch
    }

    /// Adds the capability the way Manage Capabilities does, which knows no single
    /// connection: after a removal, or to turn it on again.
    func addBack(in target: Workspace? = nil) throws {
        try CapabilityInstaller(library: env.disk.library, appVersion: SemanticVersion(1, 0, 0), sourceStore: service.sourceStore)
            .install(package, into: target ?? workspace, modelContext: context, announceCatalogMutation: false, approvalStore: approvals)
    }
}
