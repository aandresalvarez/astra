import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA
@testable import HostControlToolSupport

/// A connection turned off with its own switch reaches no run that has not
/// started, whatever the run's request had accepted before. Any other way of
/// turning things off leaves a waiting run as it was submitted.
@MainActor
@Suite("A switched-off connection reaches no waiting run", .serialized)
struct ConnectionLaunchAccessTests {
    private typealias Fixture = CapabilityConnectionFixture

    /// The definition with a skill and a tool, to see that those stay.
    private static func withSkillAndTool(_ package: inout PluginPackage) {
        let full = PluginOperationsTests.package(version: "1.0.0")
        package.skills = full.skills
        package.localTools = full.localTools
    }

    @Test("Turned off while a request waits: its run gets the other connection, its skills and its tools")
    func offWhileTheRequestWaits() throws {
        try Fixture.run(edit: Self.withSkillAndTool) { env in
            let first = try env.add("First"), second = try env.add("Second")
            let task = try env.addTask()
            let request = try env.submit(task)
            let before = TaskCapabilityResolver(task: try env.launch(request, of: task))
            try #require(Set(before.allConnectors.map(\.id)) == [first, second])
            try #require(!before.allBehaviorSkills.isEmpty && !before.allLocalTools.isEmpty)

            try env.turn(second, on: false)

            let launch = try env.launch(request, of: task)
            // The runtime copies its launch task once more.
            let again = TaskExecutionLaunchSnapshotApplicator.detachedTask(AgentTaskLaunchSnapshot(task: launch), from: launch)
            for copy in [launch, again] {
                let resolver = TaskCapabilityResolver(task: copy)
                #expect(resolver.allConnectors.map(\.id) == [first])
                #expect(!resolver.resolver.resolvedEnvironmentVariables.values.contains { $0.contains("second") })
                #expect(Set(resolver.allBehaviorSkills.map(\.id)) == Set(before.allBehaviorSkills.map(\.id)))
                #expect(Set(resolver.allLocalTools.map(\.id)) == Set(before.allLocalTools.map(\.id)))
            }
            // The store has nothing of the copy.
            #expect(ConnectionSwitch.offAccountIDs(in: env.workspace) == [second])
            #expect(!env.context.hasChanges)
        }
    }

    @Test("The last connection takes its capability off with it, and a run that waits does not get it either")
    func lastOneOffWhileTheRequestWaits() throws {
        try Fixture.run(edit: Self.withSkillAndTool) { env in
            let only = try env.add("Only")
            let task = try env.addTask()
            let request = try env.submit(task)
            try #require(env.accounts(of: try env.launch(request, of: task)) == [only])

            try env.turn(only, on: false)
            #expect(env.activation()?.isEnabled == false)
            // Off with its capability, so no switch of its own is off.
            #expect(ConnectionSwitch.offAccountIDs(in: env.workspace).isEmpty)
            #expect(ConnectionSwitch.switchedOffAccountIDs(in: env.workspace) == [only])

            let launch = try env.launch(request, of: task)
            #expect(env.accounts(of: launch).isEmpty)
            #expect(!TaskCapabilityResolver(task: launch).allBehaviorSkills.isEmpty)
            // Switched off, not missing: the run is not held for an account.
            let copy = try #require(launch.workspace)
            #expect(ConnectionSwitch.offAccountIDs(in: copy) == [only])

            try env.turn(only, on: true)
            #expect(env.accounts(of: try env.launch(request, of: task)) == [only])
        }
    }

    @Test("Its capability turned on in Manage Capabilities brings the last connection back, and turned off there keeps the run")
    func wholeCapabilityIgnoresTheLastMark() throws {
        try Fixture.run { env in
            let only = try env.add("Only")
            let task = try env.addTask()
            let request = try env.submit(task)
            try env.turn(only, on: false)
            try #require(env.accounts(of: try env.launch(request, of: task)).isEmpty)

            try env.addBack()
            #expect(ConnectionSwitch.switchedOffAccountIDs(in: env.workspace).isEmpty)
            #expect(env.accounts(of: task) == [only])
            #expect(env.accounts(of: try env.launch(request, of: task)) == [only])

            // The whole capability, not this connection: the mark of before
            // must not speak again.
            let result = env.service.disable(env.package, workspace: env.workspace, modelContext: env.context)
            try #require(result.persisted && result.problem == nil)
            #expect(env.accounts(of: task).isEmpty)
            #expect(ConnectionSwitch.switchedOffAccountIDs(in: env.workspace).isEmpty)
            #expect(env.accounts(of: try env.launch(request, of: task)) == [only])
        }
    }

    @Test("A last mark that outlived its capability's return says nothing, and is dropped")
    func aLastMarkIsSpentOnceTheCapabilityIsOn() throws {
        try Fixture.run { env in
            let only = try env.add("Only")
            try env.turn(only, on: false)
            // As an import or a recovery does: on, and no service saw it.
            WorkspaceCapabilityActivation.mutate(env.workspace) { $0.enableCapability(env.package.id) }
            try env.context.save()
            #expect(ConnectionSwitch.switchedOffAccountIDs(in: env.workspace).isEmpty)
            #expect(env.accounts(of: try env.addTask()) == [only])

            ConnectionSwitch.dropSpentMarks(in: env.workspace)
            #expect(try #require(env.activation()).configKeys.allSatisfy { !$0.contains(ConnectionSwitch.offPrefix) })
        }
    }

    @Test("A shared connection of the workspace's own list: its switch counts, taking it off the list as today does not")
    func aListedOne() throws {
        try Fixture.run { env in
            let listed = Connector(name: "Listed", serviceType: "custom", baseURL: "https://listed.example.org", authMethod: "none")
            listed.isGlobal = true
            env.context.insert(listed)
            CapabilitySharing.enableShared(listed, in: env.workspace)
            try env.context.save()
            let id = listed.id
            let task = try env.addTask()
            let request = try env.submit(task)
            try #require(env.accounts(of: try env.launch(request, of: task)) == [id])

            CapabilitySharing.disableShared(listed, in: env.workspace)
            try env.context.save()
            #expect(env.accounts(of: try env.launch(request, of: task)) == [id])

            try env.service.setOwn(.connector, id: id, on: true, in: env.workspace, modelContext: env.context)
            try env.service.setOwn(.connector, id: id, on: false, in: env.workspace, modelContext: env.context)
            #expect(ConnectionSwitch.switchedOffAccountIDs(in: env.workspace) == [id])
            #expect(env.accounts(of: try env.launch(request, of: task)).isEmpty)

            try env.service.setOwn(.connector, id: id, on: true, in: env.workspace, modelContext: env.context)
            #expect(ConnectionSwitch.switchedOffAccountIDs(in: env.workspace).isEmpty)
            #expect(env.accounts(of: try env.launch(request, of: task)) == [id])
        }
    }

    @Test("A copy of the last connection is the one that comes back, and a run that waits gets neither")
    func aCopyOfTheLastOne() throws {
        try Fixture.run { env in
            let only = try env.add("Only")
            let task = try env.addTask()
            let request = try env.submit(task)
            try env.turn(only, on: false)
            let copy = try ConnectorCredentialDuplication.duplicate(env.account(only), in: env.workspace, modelContext: env.context).id
            #expect(ConnectionSwitch.switchedOffAccountIDs(in: env.workspace) == [only, copy])
            #expect(env.accounts(of: try env.launch(request, of: task)).isEmpty)
            #expect(env.accounts(of: task).isEmpty)

            try env.addBack()
            #expect(env.accounts(of: task) == [copy])
            #expect(ConnectionSwitch.switchedOffAccountIDs(in: env.workspace) == [only])
        }
    }

    @Test("A write that waits for approval is refused while its connection is off here, also when it was the last one",
          arguments: [false, true])
    func aStagedWrite(isLast: Bool) throws {
        try Fixture.run { env in
            let id = try env.add("Issues of the team")
            if !isLast { _ = try env.add("Second") }
            let other = try env.addWorkspace("Other")
            let task = try env.addTask()
            let pending = try stage(for: env.account(id), task: task)
            let coordinator = ConnectorMutationCoordinator(modelContext: env.context)
            _ = try coordinator.prepare(task: task, pending: pending)

            // Off in another workspace says nothing about this one.
            try env.turn(id, on: true, in: other)
            try env.turn(id, on: false, in: other)
            _ = try coordinator.prepare(task: task, pending: pending)

            try env.turn(id, on: false)
            #expect(throws: ConnectorMutationCoordinatorError.connectorTurnedOff(
                name: "Issues of the team", workspace: env.workspace.name, byAuto: false)) {
                try coordinator.prepare(task: task, pending: pending)
            }

            try env.turn(id, on: true)
            let proposal = try coordinator.prepare(task: task, pending: pending)
            #expect(proposal.connectorID == id.uuidString)
        }
    }

    /// Through the writer the broker uses.
    private func stage(for account: Connector, task: AgentTask) throws -> TaskStagedConnectorMutation {
        let folder = TaskWorkspaceAccess(task: task).taskFolder
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let runID = UUID()
        let staged = try ConnectorMutationStaging.stage(
            serviceType: "jira", operation: "create_issue",
            connector: HostControlConnector(
                id: account.id.uuidString, alias: "jira", envPrefix: "JIRA_JIRA", name: account.name, serviceType: "jira",
                baseURL: account.baseURL, authMethod: "basic", env: [:], credentials: [:], config: [:]),
            target: "STAR / Bug", summary: "The filter is missing", requestMethod: "POST", requestPath: "/rest/api/2/issue",
            body: ["fields": ["project": ["key": "STAR"], "issuetype": ["name": "Bug"], "summary": "The filter is missing"]],
            configuration: HostControlToolConfiguration(taskFolder: folder, runID: runID.uuidString))
        return TaskStagedConnectorMutation(
            runID: runID, serviceType: staged.serviceType, operation: staged.operation, connectorID: staged.connectorID,
            connectorAlias: staged.connectorAlias, target: staged.target, summary: staged.summary,
            stagedPayloadPath: staged.path, requestDigest: staged.digest)
    }

    @Test("Approved after it was turned off: the run that continues does not get it, nor its key")
    func offBeforeTheApproval() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            let task = try env.addTask()
            let origin = try env.submit(task)
            try #require(env.accounts(of: try env.launch(origin, of: task)) == [first, second])
            let approval = try pause(task, origin, in: env)

            try env.turn(second, on: false)

            let resumed = try env.request(try ExecutionRequestSubmissionService.submitPermissionResume(
                message: "Continue", executionPolicy: .default, for: task, into: env.context, continuation: approval).get())
            let accepted = try #require(resumed.executionPolicySnapshot?.accountInventory)
            #expect(accepted.entries.map(\.account.id) == [first])
            let launch = try env.launch(resumed, of: task)
            #expect(env.accounts(of: launch) == [first])
            let environment = TaskCapabilityResolver(task: launch).resolver.resolvedEnvironmentVariables
            #expect(!environment.values.contains { $0.contains("second") })
        }
    }

    @Test("Approved after the last one was turned off: the run that continues gets none")
    func lastOneOffBeforeTheApproval() throws {
        try Fixture.run { env in
            let only = try env.add("Only")
            let task = try env.addTask()
            let origin = try env.submit(task)
            try #require(env.accounts(of: try env.launch(origin, of: task)) == [only])
            let approval = try pause(task, origin, in: env)

            try env.turn(only, on: false)

            let resumed = try env.request(try ExecutionRequestSubmissionService.submitPermissionResume(
                message: "Continue", executionPolicy: .default, for: task, into: env.context, continuation: approval).get())
            #expect(resumed.executionPolicySnapshot?.accountInventory?.entries.isEmpty == true)
            #expect(env.accounts(of: try env.launch(resumed, of: task)).isEmpty)
        }
    }

    @Test("Off in another workspace says nothing about a run that waits here")
    func offElsewhereKeepsIt() throws {
        try Fixture.run { env in
            let first = try env.add("First")
            let other = try env.addWorkspace("Other")
            try env.turn(first, on: true, in: other)
            let task = try env.addTask()
            let request = try env.submit(task)
            try env.turn(first, on: false, in: other)
            #expect(env.accounts(of: try env.launch(request, of: task)) == [first])
        }
    }

    @Test("An account the workspace no longer has was not switched off: the run keeps it as submitted",
          arguments: ["deleted", "moved"])
    func goneIsNotOff(how: String) throws {
        try Fixture.run { env in
            let account = Connector(name: "Own", serviceType: "custom", baseURL: "https://own.example.org", authMethod: "none")
            account.workspace = env.workspace
            env.context.insert(account)
            let id = account.id
            let task = try env.addTask()
            let request = try env.submit(task)
            try #require(env.accounts(of: try env.launch(request, of: task)) == [id])
            if how == "deleted" { env.context.delete(account) } else { account.workspace = try env.addWorkspace("Other") }
            try env.context.save()
            #expect(env.accounts(of: try env.launch(request, of: task)) == [id])
        }
    }

    /// A run of `request` that stopped to ask for a permission.
    private func pause(_ task: AgentTask, _ request: TaskTurnRequest, in env: Fixture) throws -> PermissionApprovalContinuation {
        let run = TaskRun(task: task)
        env.context.insert(run)
        run.status = .failed
        run.typedStopReason = .permissionApprovalRequired
        request.runID = run.id
        request.state = .failed
        request.terminalAt = Date()
        task.status = .pendingUser
        try env.context.save()
        return TaskPermissionContinuation.capture(task: task, run: run, modelContext: env.context)
    }
}
