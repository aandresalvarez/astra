import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
@testable import WorkspaceToolSupport

/// Docker takes programs to run on the Mac from `DOCKER_CONFIG`, so it lies
/// where no container can write it.
@Suite("Task Docker client directory", .serialized)
@MainActor
struct TaskDockerClientDirectoryTests {
    private static let planted = #"{"credsStore":"planted"}"#
    private let root = TaskDockerClientDirectory.currentRoot

    @Test("It has a folder of its own in the channel's Application Support folder")
    func path() throws {
        let f = try Fixture(); defer { f.cleanup() }
        for channel in [AppChannel.development, .production] {
            let support = AppChannelStoragePaths.applicationSupportDirectory(for: channel, environment: [:])
            #expect(TaskDockerClientDirectory.root(for: channel, environment: [:]).path
                == support.appendingPathComponent("DockerClients").path)
            #expect(TaskRuntimeHelperDirectory.root(for: channel, environment: [:]).path
                == support.appendingPathComponent("RuntimeHelpers").path)
        }
        #expect(f.directory.hasPrefix(root.path + "/\(f.task.id.uuidString)-"))
        // A sandboxed run may write this one and never the helpers.
        #expect(!TaskRuntimeHelperDirectory.isReached(byMountOf: f.directory))
    }

    @Test("A run gets ASTRA's settings, whatever is planted in the old place or this one")
    func plantedSettingsAreNotUsed() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let runID = UUID(), prefix = String(runID.uuidString.prefix(8))
        let old = f.taskFolder + "/.runtime/docker-client/" + prefix
        let new = f.directory + "/" + prefix
        for folder in [old, new] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try Self.planted.write(toFile: folder + "/config.json", atomically: true, encoding: .utf8)
        }
        let variables = f.variables(runID: runID)
        #expect(variables["DOCKER_CONFIG"] == new)
        #expect(try String(contentsOfFile: new + "/config.json", encoding: .utf8) == DockerClientSettings.contents)
        let mode = try FileManager.default.attributesOfItem(atPath: f.directory)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o700)

    }

    @Test("Docker does not start when its settings cannot be written")
    func noDockerWithoutSettings() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let docker = f.root + "/docker", started = f.root + "/started", personal = f.root + "/personal"
        try "#!/bin/sh\ntouch '\(started)'\n".write(toFile: docker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: docker)
        try FileManager.default.createDirectory(atPath: personal, withIntermediateDirectories: true)
        try Self.planted.write(toFile: personal + "/config.json", atomically: true, encoding: .utf8)
        // A link in place of the folder, and a `config.json` that stays.
        let link = f.root + "/link", kept = f.root + "/kept"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: personal)
        try FileManager.default.createDirectory(atPath: kept + "/config.json/in-the-way", withIntermediateDirectories: true)

        var variables = f.variables(runID: UUID())
        variables["ASTRA_WORKSPACE_DOCKER_EXECUTABLE"] = docker
        func run(_ folder: String?) throws -> WorkspaceCommandResult {
            variables["DOCKER_CONFIG"] = folder
            return DockerWorkspaceCommandExecutor(configuration: try .fromEnvironment(variables)).run(command: "true", timeoutSeconds: 10)
        }
        // None named: it does not pick one a run could write.
        for folder in [nil, "", "relative", link, link + "/", kept] {
            let result = try run(folder)
            #expect(result.exitCode != 0 && result.stderr == DockerClientSettings.unavailableMessage, "\(folder ?? "none")")
            #expect(!FileManager.default.fileExists(atPath: started), "\(folder ?? "none")")
        }
        #expect(try String(contentsOfFile: personal + "/config.json", encoding: .utf8) == Self.planted)
        #expect(try run(f.root + "/settings").exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: started))
    }

    @Test("The tool writes the settings again before each Docker command")
    func toolReplacesPlantedSettings() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let docker = f.root + "/docker"
        try "#!/bin/sh\ncat \"$DOCKER_CONFIG/config.json\"\n".write(toFile: docker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: docker)
        var variables = f.variables(runID: UUID())
        variables["ASTRA_WORKSPACE_DOCKER_EXECUTABLE"] = docker
        let executor = DockerWorkspaceCommandExecutor(configuration: try .fromEnvironment(variables))
        let config = try #require(variables["DOCKER_CONFIG"]) + "/config.json"
        for _ in 0..<2 {
            try Self.planted.write(toFile: config, atomically: true, encoding: .utf8)
            let output = executor.run(command: "true", timeoutSeconds: 10).stdout
            #expect(output.contains("auths") && !output.contains("planted"))
        }
    }

    @Test("The settings are never written through a link")
    func linksAreNotFollowed() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let personal = f.root + "/personal", runID = UUID()
        try FileManager.default.createDirectory(atPath: personal, withIntermediateDirectories: true)
        try Self.planted.write(toFile: personal + "/config.json", atomically: true, encoding: .utf8)
        let run = try #require(TaskDockerClientDirectory.prepare(for: f.task, runID: runID))

        // A link in place of the file is replaced, and what it names is kept.
        try FileManager.default.removeItem(atPath: run + "/config.json")
        try FileManager.default.createSymbolicLink(atPath: run + "/config.json", withDestinationPath: personal + "/config.json")
        #expect(TaskDockerClientDirectory.prepare(for: f.task, runID: runID) == run)
        #expect(try String(contentsOfFile: run + "/config.json", encoding: .utf8) == DockerClientSettings.contents)
        #expect(try FileManager.default.contentsOfDirectory(atPath: run) == ["config.json"])

        // A link in place of the folder is refused, and an inherited value
        // does not take over.
        try FileManager.default.removeItem(atPath: run)
        try FileManager.default.createSymbolicLink(atPath: run, withDestinationPath: personal)
        #expect(TaskDockerClientDirectory.prepare(for: f.task, runID: runID) == nil)
        #expect(f.variables(runID: runID)["DOCKER_CONFIG"] == "")
        #expect(try String(contentsOfFile: personal + "/config.json", encoding: .utf8) == Self.planted)
    }

    @Test("A run whose commands ASTRA relays gets no access to the folder")
    func relayedRun() throws {
        let f = try Fixture(); defer { f.cleanup() }
        for (runtime, granted) in [(AgentRuntimeID.claudeCode, true), (.openCodeCLI, false)] {
            let plan = f.resources(runID: UUID(), runtime: runtime)
            #expect(plan.hostPathGrants.contains { $0.path.contains("/DockerClients-") } == granted, "\(runtime.rawValue)")
            #expect((plan.dockerClientFolder != nil) == granted, "\(runtime.rawValue)")
        }
    }

    @Test("No mount of a container launch reaches it, and a saved one that would is refused")
    func mounts() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let mounts = try f.plan(mounts: []).get().executionEnvironment.mounts
        #expect(mounts.contains { $0.role == .taskFolder } && mounts.contains { $0.role == .workspace })
        #expect(!mounts.contains { TaskHostFolders.isReached(byMountOf: $0.hostPath) })
        let run = try #require(TaskDockerClientDirectory.prepare(for: f.task, runID: UUID()))
        let link = f.root + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: root.path)
        var paths: [String] = [f.directory, run, run + "/config.json", link]
        for folder in [root.path] + AppChannel.allCases.map({ TaskDockerClientDirectory.root(for: $0, environment: [:]).path }) {
            paths += [folder, folder + "/some-task/run"]
            paths.append("/System/Volumes/Data" + (ExecutionSandbox.canonicalize(folder) ?? "") + "/not-yet")
        }
        // Another way to name a folder that Docker would make there.
        paths += [link + "/not-yet", root.path.uppercased() + "/not-yet"]
        for path in paths {
            for access in [ExecutionEnvironmentMountAccess.readWrite, .readOnly] {
                let mount = ExecutionEnvironmentMount(hostPath: path, containerPath: "/data", access: access, role: .additionalPath)
                guard case .failure(let error) = f.plan(mounts: [mount]) else {
                    Issue.record("\(path) was mounted")
                    continue
                }
                #expect(error == .forbiddenMount(path))
            }
        }
    }

    @Test("A sandboxed run may write its Docker folder and not the helpers", arguments: [ExecutionSandboxReadScope.audit, .enforce])
    func sandboxedRun(readScope: ExecutionSandboxReadScope) throws {
        guard FileManager.default.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let f = try Fixture(); defer { f.cleanup() }
        let runID = UUID()
        let resources = f.resources(runID: runID, runtime: .claudeCode)
        let folder = try #require(TaskDockerClientDirectory.prepare(for: f.task, runID: runID))
        #expect(resources.hostWritablePaths.contains { $0.hasSuffix(folder) })
        let helpers = try #require(TaskRuntimeHelperDirectory.path(for: f.task))
        defer { TaskRuntimeHelperDirectory.remove([helpers]) }
        try TaskRuntimeHelperDirectory.create(helpers)
        // Of the temporary folder the run gets only its own, as in the app.
        var plan = f.launchPlan(environment: ["PATH": helpers + ":/usr/bin:/bin", "TMPDIR": f.root]).readingRuntimeHelpers()
        func status(_ script: String) throws -> Int32 {
            plan.arguments = ["-c", script]
            guard case .applied(let wrapped, _) = ExecutionSandbox.decide(
                plan: plan, providerHomeDirectory: "", additionalWritablePaths: resources.hostWritablePaths,
                dockerClientFolder: resources.dockerClientFolder,
                settings: ExecutionSandboxSettings(enforcement: .strict, readScope: readScope)
            ) else { throw CocoaError(.featureUnsupported) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: wrapped.executablePath)
            process.arguments = wrapped.arguments
            process.environment = wrapped.environment
            process.currentDirectoryURL = URL(fileURLWithPath: wrapped.currentDirectory)
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        #expect(try status("cat '\(folder)/config.json' && echo x > '\(folder)/new' && mv '\(folder)/new' '\(folder)/config.json'") == 0)
        #expect(try status("echo x > '\(helpers)/git'") != 0)
        #expect(try status("echo x > '\(root.path)/other-task'") != 0)
    }

    @Test("No writable folder opens a Docker folder but the one ASTRA gave the run")
    func widerGrant() throws {
        guard FileManager.default.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let f = try Fixture(); defer { f.cleanup() }
        let own = try #require(TaskDockerClientDirectory.prepare(for: f.task, runID: UUID()))
        let other = try #require(TaskDockerClientDirectory.prepare(for: f.task, runID: UUID()))
        let work = f.root + "/work"
        try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
        for wide in [root.deletingLastPathComponent().path, root.path, f.directory] {
            for granted in [true, false] {
                let written = [work, own, other].map { $0 + "/written" }
                for path in written { try? FileManager.default.removeItem(atPath: path) }
                var plan = f.launchPlan(environment: ["PATH": "/usr/bin:/bin", "TMPDIR": work])
                plan.arguments = ["-c", written.map { "echo x > '\($0)'" }.joined(separator: "; ") + "; mv '\(f.directory)' '\(f.directory)-aside'"]
                guard case .applied(let wrapped, _) = ExecutionSandbox.decide(
                    plan: plan, providerHomeDirectory: "", additionalWritablePaths: [wide, own, other],
                    dockerClientFolder: granted ? own : nil,
                    settings: ExecutionSandboxSettings(enforcement: .strict, readScope: .open)
                ) else {
                    Issue.record("\(wide) was not sandboxed")
                    continue
                }
                let process = Process()
                process.executableURL = URL(fileURLWithPath: wrapped.executablePath)
                process.arguments = wrapped.arguments
                process.environment = wrapped.environment
                process.currentDirectoryURL = URL(fileURLWithPath: work)
                process.standardError = FileHandle.nullDevice
                try process.run()
                process.waitUntilExit()
                #expect(written.map { FileManager.default.fileExists(atPath: $0) } == [true, granted, false], "\(wide)")
                #expect(FileManager.default.fileExists(atPath: f.directory), "\(wide)")
                // What ASTRA reads as the sandbox's own refusal, which stops the run.
                let receipt = try #require(wrapped.executionSandboxBoundaryReceipt)
                let explained = written.map { receipt.explains(RuntimeSandboxFileDenial(operation: .write, path: $0, detail: "")) }
                #expect(explained == [false, !granted, true], "\(wide)")
            }
        }
        // The folders of every channel, also for the commands ASTRA sandboxes.
        for channel in AppChannel.allCases {
            let folder = TaskDockerClientDirectory.root(for: channel, environment: [:])
            let denied = TaskRuntimeHelperDirectory.folderDeniedToRuns(for: folder.path)
            for writable in [folder.deletingLastPathComponent().path, folder.path, folder.path + "/some-task/run"] {
                #expect(ExecutionSandbox.protectedWriteDenyRoots(writableRoots: [writable]).contains(denied))
                #expect(ExecutionSandbox.dockerClientRunFolders(in: [writable], granted: writable).isEmpty)
            }
        }
    }

    @Test("It goes away with its task or workspace, and with a task the store no longer has")
    func removal() throws {
        for deletesWorkspace in [false, true] {
            let f = try Fixture(); defer { f.cleanup() }
            let other = try Fixture(); defer { other.cleanup() }
            for task in [f.task, other.task] { #expect(TaskDockerClientDirectory.prepare(for: task, runID: UUID()) != nil) }
            let coordinator = TaskLifecycleCoordinator(modelContext: f.modelContext, taskQueue: TaskQueue(poolSize: 0))
            let directory = f.directory
            if deletesWorkspace {
                #expect(coordinator.deleteWorkspace(f.workspace, existingWorkspaces: [f.workspace]).persisted)
            } else {
                #expect(coordinator.deleteTask(f.task))
            }
            #expect(!FileManager.default.fileExists(atPath: directory))
            #expect(FileManager.default.fileExists(atPath: other.directory))

            // `.unknown` for every other id: tests that run beside this one.
            TaskHostFolders.sweep { $0 == other.task.id ? .idle : .unknown }
            #expect(FileManager.default.fileExists(atPath: other.directory))
            TaskHostFolders.sweep { $0 == other.task.id ? .missing : .unknown }
            #expect(!FileManager.default.fileExists(atPath: other.directory))
        }
    }

    @Test("A copy of the task that is still there keeps the folder both use", arguments: [false, true])
    func duplicateKeepsIt(deletesWorkspace: Bool) throws {
        let f = try Fixture(); defer { f.cleanup() }
        let copy = Workspace(name: "Copy", primaryPath: f.root)
        f.modelContext.insert(copy)
        let twin = AgentTask(title: "Docker", goal: "test", workspace: copy, runtime: .claudeCode)
        twin.id = f.task.id
        f.modelContext.insert(twin)
        try f.modelContext.save()
        let directory = f.directory
        #expect(TaskDockerClientDirectory.path(for: twin) == directory)
        #expect(TaskDockerClientDirectory.prepare(for: f.task, runID: UUID()) != nil)
        let coordinator = TaskLifecycleCoordinator(modelContext: f.modelContext, taskQueue: TaskQueue(poolSize: 0))
        if deletesWorkspace {
            #expect(coordinator.deleteWorkspace(copy, existingWorkspaces: [f.workspace, copy]).persisted)
        } else {
            #expect(coordinator.deleteTask(twin))
        }
        #expect(FileManager.default.fileExists(atPath: directory))
        #expect(coordinator.deleteTask(f.task))
        #expect(!FileManager.default.fileExists(atPath: directory))
    }

    @MainActor
    private struct Fixture {
        let container: ModelContainer
        let root: String
        let workspace: Workspace
        let task: AgentTask

        var modelContext: ModelContext { container.mainContext }
        var taskFolder: String { TaskWorkspaceAccess(task: task).taskFolder }
        var directory: String { TaskDockerClientDirectory.path(for: task) ?? "" }

        init() throws {
            container = try ModelContainer(
                for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
                configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
            )
            root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-docker-client-\(UUID().uuidString)").path
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            workspace = Workspace(name: "Docker", primaryPath: root)
            container.mainContext.insert(workspace)
            task = AgentTask(title: "Docker", goal: "test", workspace: workspace, runtime: .claudeCode)
            container.mainContext.insert(task)
            try container.mainContext.save()
        }

        func environment(mounts: [ExecutionEnvironmentMount]) -> WorkspaceExecutionEnvironment {
            WorkspaceExecutionEnvironment(
                id: "image:test", kind: .dockerImage, displayName: "Test", image: "astra/test:latest", mounts: mounts
            )
        }

        func variables(runID: UUID) -> [String: String] {
            DockerWorkspaceMCPProjection.environmentVariables(
                task: task, environment: environment(mounts: []), currentDirectory: root, runID: runID
            )
        }

        func resources(runID: UUID, runtime: AgentRuntimeID) -> TaskLaunchResourcePlan {
            TaskLaunchResourceResolver.resolve(
                task: task, runID: runID, runtime: runtime, phase: "run", prompt: "test", contextText: "", workspacePath: root,
                executionEnvironment: environment(mounts: []), gitCredentialContextProvider: { _, _, _, _ in .empty }
            )
        }

        func launchPlan(environment: [String: String]) -> AgentRuntimeProcessLaunchPlan {
            AgentRuntimeProcessLaunchPlan(
                runtime: .claudeCode, executablePath: "/bin/sh", arguments: ["-c", "true"], currentDirectory: root,
                environment: environment, browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false,
                providerDetectedFields: [:], commandPlannedFields: [:]
            )
        }

        func plan(mounts: [ExecutionEnvironmentMount]) -> Result<AgentRuntimeProcessLaunchPlan, DockerExecutionPlanningError> {
            DockerExecutionPlanner.plan(
                base: launchPlan(environment: ["PATH": "/usr/bin:/bin"]), environment: environment(mounts: mounts),
                task: task, runID: UUID()
            )
        }

        func cleanup() {
            TaskRuntimeHelperDirectory.remove([directory])
            try? FileManager.default.removeItem(atPath: root)
        }
    }
}
