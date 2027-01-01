import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The programs ASTRA puts first on the provider's `PATH` lie where no
/// container and no sandboxed run can replace them.
@Suite("Task runtime helper directory", .serialized)
@MainActor
struct TaskRuntimeHelperDirectoryTests {
    private static let browser = ["ASTRA_BROWSER_URL": "http://127.0.0.1:59638", "ASTRA_BROWSER_TOKEN": "ASTRA_TEST_BROWSER_TOKEN"]
    private let root = TaskRuntimeHelperDirectory.currentRoot

    // MARK: - The path

    @Test("One folder per task, in the channel's own Application Support folder")
    func onePathPerTask() throws {
        let id = UUID()
        let base = URL(fileURLWithPath: "/data/RuntimeHelpers")
        let path = try #require(TaskRuntimeHelperDirectory.path(taskID: id, taskFolder: "/work/a/.astra/tasks/1", root: base))
        #expect(path.hasPrefix("/data/RuntimeHelpers/\(id.uuidString)-"))
        #expect(!path.contains(":"), "a colon would split it on PATH")
        #expect(path == TaskRuntimeHelperDirectory.path(taskID: id, taskFolder: "/work/a/.astra/tasks/1/", root: base))
        // A copied workspace keeps its tasks' ids.
        #expect(path != TaskRuntimeHelperDirectory.path(taskID: id, taskFolder: "/work/b/.astra/tasks/1", root: base))
        #expect(path != TaskRuntimeHelperDirectory.path(taskID: UUID(), taskFolder: "/work/a/.astra/tasks/1", root: base))
        #expect(TaskRuntimeHelperDirectory.path(taskID: id, taskFolder: " ", root: base) == nil)

        let roots = [AppChannel.development, .production].map { TaskRuntimeHelperDirectory.root(for: $0, environment: [:]).path }
        #expect(roots[0] != roots[1])
        for (channel, path) in zip([AppChannel.development, .production], roots) {
            #expect(path == AppChannelStoragePaths.applicationSupportDirectory(for: channel, environment: [:])
                .appendingPathComponent("RuntimeHelpers").path)
            // A test run never reaches the app's own folder.
            #expect(!root.path.hasPrefix(path))
        }
        // Every channel's, not only the running one's.
        for channel in AppChannel.allCases {
            #expect(TaskRuntimeHelperDirectory.protectedRoots.contains(
                TaskRuntimeHelperDirectory.root(for: channel, environment: [:]).path
            ))
        }
        #expect(TaskRuntimeHelperDirectory.protectedRoots.contains(root.path))
    }

    @Test("Only the listings still name the old folder")
    func nothingWritesTheOldFolder() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var named: Set<String> = []
        for folder in ["Astra", "ASTRACore", "Tools"] {
            let base = repository.appendingPathComponent(folder)
            let files = try #require(FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                if try String(contentsOf: file, encoding: .utf8).contains("\".runtime-bin") { named.insert(file.lastPathComponent) }
            }
        }
        #expect(named == ["TaskDiagnosticsIndex.swift", "WorkspaceFileIndexService.swift", "TaskOutputArtifactPathPolicy.swift"])
    }

    // MARK: - Writers and PATH

    @Test("The helpers are written there, and nothing of them in the task folder")
    func writersUseIt() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let written = AgentRuntimeProcessRunner.pathPrefix(for: f.task, taskEnv: Self.browser)
        // The browser helper needs the installed tool; a stand-in covers it.
        let browser = AgentRuntimeProcessRunner.prepareBrowserToolShimIfNeeded(
            task: f.task, taskEnv: Self.browser, realToolPath: "/bin/echo"
        )
        #expect(written == [f.helpers] && browser == f.helpers)
        #expect(AgentRuntimeProcessRunner.browserToolShimDirectory(for: f.task, taskEnv: Self.browser) == f.helpers)
        for name in ["ssh", "astra-browser"] {
            #expect(FileManager.default.isExecutableFile(atPath: f.helpers + "/" + name))
        }
        let mode = try FileManager.default.attributesOfItem(atPath: f.helpers)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o700)
        let left = FileManager.default.enumerator(atPath: f.root)?.compactMap { $0 as? String } ?? []
        #expect(!left.contains { ["ssh", "astra-browser", ".runtime-bin"].contains(($0 as NSString).lastPathComponent) })
    }

    @Test("Every provider's PATH has the new folder and never one an earlier version left")
    func providerPath() throws {
        for runtime in AgentRuntimeAdapterRegistry.runtimeIDs {
            let f = try Fixture(runtime: runtime); defer { f.cleanup() }
            let old = f.taskFolder + "/.runtime-bin"
            try FileManager.default.createDirectory(atPath: old, withIntermediateDirectories: true)
            try "#!/bin/sh\n".write(toFile: old + "/ssh", atomically: true, encoding: .utf8)

            let plan = AgentRuntimeAdapterRegistry.adapter(for: runtime).makeProcessLaunchPlan(context: f.context)
            let path = (plan.environment["PATH"] ?? "").components(separatedBy: ":")
            #expect(path.first == f.helpers, "\(runtime.rawValue)")
            #expect(!path.contains { $0.contains(".runtime-bin") }, "\(runtime.rawValue)")
        }
    }

    // MARK: - Containers

    @Test("No mount of a container launch reaches the helpers")
    func mountsStayOutside() throws {
        let f = try Fixture(); defer { f.cleanup() }
        for access in [TaskExecutionResourceAccess.exclusive, .shared] {
            let plan = try f.plan(mounts: [], workspaceAccess: access).get()
            let mounts = plan.executionEnvironment.mounts
            #expect(mounts.contains { $0.role == .taskFolder } && mounts.contains { $0.role == .workspace })
            #expect(!mounts.contains { TaskRuntimeHelperDirectory.isReached(byMountOf: $0.hostPath) })
            #expect(plan.environment["PATH"] == f.basePath)
        }
    }

    @Test("A saved mount that would reach the helpers is refused in every role", arguments: [
        ExecutionEnvironmentMountRole.workspace, .taskFolder, .additionalPath, .input, .credential
    ])
    func reachingMountsAreRefused(role: ExecutionEnvironmentMountRole) throws {
        let f = try Fixture(); defer { f.cleanup() }
        let link = f.root + "/link"
        try TaskRuntimeHelperDirectory.create(f.helpers)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: root.path)
        let channels = AppChannel.allCases.map { TaskRuntimeHelperDirectory.root(for: $0, environment: [:]) }
        var paths: [String] = [f.helpers, f.helpers + "/ssh", link]
        for folder in [root] + channels {
            paths += [folder.deletingLastPathComponent().path, folder.path, folder.path + "/some-task"]
            let alias = "/System/Volumes/Data" + (ExecutionSandbox.canonicalize(folder.path) ?? "")
            paths += [alias, alias + "/not-yet"]
        }
        // Docker makes a folder that is not there yet, and these name one of
        // theirs in another way, as the data volume does above.
        let dangling = f.root + "/dangling"
        try FileManager.default.createSymbolicLink(atPath: dangling, withDestinationPath: root.path + "/not-yet")
        paths += [link + "/not-yet", dangling, root.path.uppercased() + "/not-yet"]
        for path in paths {
            for access in [ExecutionEnvironmentMountAccess.readWrite, .readOnly] {
                let mount = ExecutionEnvironmentMount(hostPath: path, containerPath: "/data", access: access, role: role)
                guard case .failure(let error) = f.plan(mounts: [mount]) else {
                    Issue.record("\(path) was mounted as \(role.rawValue)")
                    continue
                }
                #expect(error == .forbiddenMount(path))
            }
        }
        // Names that Docker or macOS understand and this Mac cannot place.
        for path in ["/host_mnt" + root.path, "/mnt/mac" + root.path, "/.nofollow" + root.path, "/.resolve/1" + root.path, "/tmp/../host_mnt/Users"] {
            #expect(TaskRuntimeHelperDirectory.isReached(byMountOf: path), "\(path)")
        }
        // A disk that tells `/Users` from `/users` is asked for the first.
        for path in ["/Users/someone/project", "/System/Volumes/Data/Users/someone/project"] {
            #expect(ContainerCredentialLaunchGate.isPlaced(path) { $0 == "/Users" }, "\(path)")
        }
        #expect(ContainerCredentialLaunchGate.isPlaced("/Volumes/Work/project") { $0 == "/Volumes" })
        // ASTRA's other folders stay usable: a task's checkout can be in one.
        #expect(!TaskRuntimeHelperDirectory.isReached(byMountOf: root.deletingLastPathComponent().path + "/WorkspaceCopies"))
    }

    @Test("A mount that holds a link on the way to the helpers is refused", arguments: [false, true])
    func mountsHoldingLinksAreRefused(relative: Bool) throws {
        let f = try Fixture(); defer { f.cleanup() }
        let files = FileManager.default
        for folder in ["Support/Astra/Copies", "hops/deep", "elsewhere/helpers/some-task", "elsewhere/other"] {
            try files.createDirectory(atPath: f.root + "/" + folder, withIntermediateDirectories: true)
        }
        // Support/Astra/RuntimeHelpers -> hops/deep/hop -> elsewhere/helpers
        let helpers = f.root + "/Support/Astra/RuntimeHelpers"
        try files.createSymbolicLink(atPath: helpers, withDestinationPath: (relative ? "../.." : f.root) + "/hops/deep/hop")
        try files.createSymbolicLink(atPath: f.root + "/hops/deep/hop", withDestinationPath: (relative ? "../.." : f.root) + "/elsewhere/helpers")
        for path in ["", "/Support", "/Support/Astra", "/Support/Astra/RuntimeHelpers", "/hops", "/hops/deep", "/hops/deep/hop",
                     "/elsewhere", "/elsewhere/helpers", "/elsewhere/helpers/some-task", "/SUPPORT/ASTRA"] {
            #expect(TaskRuntimeHelperDirectory.isReached(byMountOf: f.root + path, roots: [helpers]), "\(path)")
        }
        for path in ["/Support/Astra/Copies", "/elsewhere/other", "/unrelated"] {
            #expect(!TaskRuntimeHelperDirectory.isReached(byMountOf: f.root + path, roots: [helpers]), "\(path)")
        }
        // A link that leads to itself ends the search.
        try files.createSymbolicLink(atPath: f.root + "/loop", withDestinationPath: f.root + "/loop")
        #expect(TaskRuntimeHelperDirectory.isReached(byMountOf: f.root, roots: [f.root + "/loop/helpers"]))
    }

    // MARK: - Sandboxed runs on the Mac

    @Test("A sandboxed run executes a helper and cannot change it", arguments: [ExecutionSandboxReadScope.audit, .enforce])
    func sandboxedRun(readScope: ExecutionSandboxReadScope) throws {
        guard FileManager.default.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let f = try Fixture(); defer { f.cleanup() }
        let helper = f.helpers + "/astra-browser"
        try TaskRuntimeHelperDirectory.write("#!/bin/sh\necho helper\n", to: helper)

        // Outside what the run may write, then under a folder it may write.
        for temporary in [f.root, root.deletingLastPathComponent().path] {
            let base = f.launchPlan(environment: ["PATH": f.helpers + ":/usr/bin:/bin", "TMPDIR": temporary]).readingRuntimeHelpers()
            func run(_ script: String) throws -> (status: Int32, output: String) {
                var plan = base
                plan.arguments = ["-c", script]
                let decision = ExecutionSandbox.decide(
                    plan: plan, providerHomeDirectory: "",
                    settings: ExecutionSandboxSettings(enforcement: .strict, readScope: readScope)
                )
                guard case .applied(let wrapped, _) = decision else { throw CocoaError(.featureUnsupported) }
                let process = Process(), output = Pipe()
                process.executableURL = URL(fileURLWithPath: wrapped.executablePath)
                process.arguments = wrapped.arguments
                process.environment = wrapped.environment
                process.currentDirectoryURL = URL(fileURLWithPath: wrapped.currentDirectory)
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return (process.terminationStatus, String(decoding: data, as: UTF8.self))
            }
            #expect(try run("astra-browser").output == "helper\n")
            #expect(try run("echo ok > '\(f.root)/written' && cat '\(f.root)/written'").output == "ok\n")
            #expect(try run("echo changed > '\(helper)'").status != 0)
            #expect(try run("mv '\(f.helpers)' '\(f.helpers)-aside'").status != 0)
            #expect(try run("echo x > '\(f.helpers)/git'").status != 0)
            #expect(try String(contentsOfFile: helper, encoding: .utf8) == "#!/bin/sh\necho helper\n")
        }
    }

    @Test("No writable folder opens the helpers to a run, also one with none on its PATH")
    func noGrantOpensThem() throws {
        guard FileManager.default.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let f = try Fixture(); defer { f.cleanup() }
        let helper = f.helpers + "/ssh"
        try TaskRuntimeHelperDirectory.write("#!/bin/sh\n", to: helper)
        let work = f.root + "/work"
        try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
        let environment = ["PATH": f.basePath, "TMPDIR": work]
        let settings = ExecutionSandboxSettings(enforcement: .strict, readScope: .open)
        let script = "echo ok > '\(work)/written'; echo changed > '\(helper)'; echo x > '\(f.helpers)/git'; mv '\(f.helpers)' '\(f.helpers)-aside'"

        // A folder that holds them, theirs, one task's, and one helper.
        for granted in [root.deletingLastPathComponent().path, root.path, f.helpers, helper] {
            var plan = f.launchPlan(environment: environment).readingRuntimeHelpers()
            plan.arguments = ["-c", script]
            guard case .applied(let provider, _) = ExecutionSandbox.decide(
                plan: plan, providerHomeDirectory: "", additionalWritablePaths: [granted], settings: settings
            ), case .applied(let executable, let arguments, _) = ExecutionSandbox.decideForCommand(
                executablePath: "/bin/sh", arguments: ["-c", script], currentDirectory: work, environment: environment,
                additionalWritablePaths: [granted], homeWritableRelativePaths: [], settings: settings
            ) else {
                Issue.record("\(granted) was not sandboxed")
                continue
            }
            for (path, arguments) in [(provider.executablePath, provider.arguments), (executable, arguments)] {
                try? FileManager.default.removeItem(atPath: work + "/written")
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments
                process.environment = environment
                process.currentDirectoryURL = URL(fileURLWithPath: work)
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try process.run()
                process.waitUntilExit()
                #expect(FileManager.default.fileExists(atPath: work + "/written"), "the run itself works")
                #expect((try? String(contentsOfFile: helper, encoding: .utf8)) == "#!/bin/sh\n", "\(granted)")
                #expect((try? FileManager.default.contentsOfDirectory(atPath: f.helpers)) == ["ssh"], "\(granted)")
            }
        }
    }

    @Test("The write is denied for every channel, and other read-only paths keep their rule")
    func deniedForEveryChannel() throws {
        for channel in AppChannel.allCases {
            let folder = TaskRuntimeHelperDirectory.root(for: channel, environment: [:])
            // Not every channel has a folder on this Mac.
            let denied = TaskRuntimeHelperDirectory.folderDeniedToRuns(for: folder.path)
            for writable in [folder.deletingLastPathComponent().path, folder.path, folder.path + "/some-task"] {
                #expect(ExecutionSandbox.protectedWriteDenyRoots(writableRoots: [writable]).contains(denied))
            }
        }
        // A run could make a folder that is not there yet a link to its own.
        let f = try Fixture(); defer { f.cleanup() }
        let channel = f.root + "/AstraBeta", helpers = channel + "/RuntimeHelpers"
        #expect(TaskRuntimeHelperDirectory.folderDeniedToRuns(for: helpers) == channel)
        try FileManager.default.createDirectory(atPath: channel, withIntermediateDirectories: true)
        #expect(TaskRuntimeHelperDirectory.folderDeniedToRuns(for: helpers) == helpers)
        #expect(ExecutionSandbox.protectedWriteDenyRoots(writableRoots: ["/work"]).isEmpty)
        // A workspace inside a read-only input stays writable.
        #expect(ExecutionSandbox.protectedWriteDenyRoots(paths: ["/work"], writableRoots: ["/work/checkout"]).isEmpty)
        #expect(ExecutionSandbox.protectedWriteDenyRoots(paths: ["/work/input"], writableRoots: ["/work"]) == ["/work/input"])
    }

    @Test("A link on the way to a protected folder cannot be replaced", arguments: ["Support", "Support/AstraDev", "Support/AstraDev/RuntimeHelpers"])
    func linksOnTheWayStay(linked: String) throws {
        guard FileManager.default.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let f = try Fixture(); defer { f.cleanup() }
        let files = FileManager.default
        // The link leads to another one, which lies in a folder of its own.
        let link = f.root + "/work/" + linked, hop = f.root + "/work/hops/hop", elsewhere = f.root + "/elsewhere"
        let helpers = f.root + "/work/Support/AstraDev/RuntimeHelpers"
        let rest = String(helpers.dropFirst(link.count))
        try files.createDirectory(atPath: elsewhere + rest, withIntermediateDirectories: true)
        try files.createDirectory(atPath: (link as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try files.createDirectory(atPath: (hop as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try files.createSymbolicLink(atPath: hop, withDestinationPath: elsewhere)
        try files.createSymbolicLink(atPath: link, withDestinationPath: hop)
        try "kept".write(toFile: helpers + "/ssh", atomically: true, encoding: .utf8)

        var plan = f.launchPlan(environment: ["PATH": f.basePath, "TMPDIR": f.root + "/work"])
            .addingSandboxProtectedWriteDenyPaths([helpers])
        // Each level in turn, the link and the folders above and below it.
        let levels = ["hops/hop", "hops", "Support/AstraDev/RuntimeHelpers", "Support/AstraDev", "Support"].map { f.root + "/work/" + $0 }
        let attempts = levels.map { "mv '\($0)' '\($0)-aside'; rm -f '\($0)'; mkdir -p '\(helpers)'; echo changed > '\(helpers)/ssh'; " }
        plan.arguments = ["-c", "echo ok > '\(f.root)/work/written'; " + attempts.joined()]
        guard case .applied(let wrapped, _) = ExecutionSandbox.decide(
            plan: plan, providerHomeDirectory: "", settings: ExecutionSandboxSettings(enforcement: .strict, readScope: .open)
        ) else {
            Issue.record("not sandboxed")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: wrapped.executablePath)
        process.arguments = wrapped.arguments
        process.environment = wrapped.environment
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(files.fileExists(atPath: f.root + "/work/written"), "the run itself works")
        #expect((try? files.destinationOfSymbolicLink(atPath: link)) == hop)
        #expect((try? files.destinationOfSymbolicLink(atPath: hop)) == elsewhere)
        #expect((try? String(contentsOfFile: helpers + "/ssh", encoding: .utf8)) == "kept")
    }

    @Test("A launch may read the helpers on its PATH, and gets no grant without them")
    func readGrant() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let runner = AgentRuntimeProcessRunner(sandboxSettingsProvider: { _ in
            ExecutionSandboxSettings(enforcement: .off, readScope: .enforce)
        })
        let adapter = AgentRuntimeAdapterRegistry.adapter(for: .claudeCode)
        guard case .plan(let plan) = runner.sandboxedPlan(adapter: adapter, context: f.context) else {
            Issue.record("The launch was blocked")
            return
        }
        #expect(TaskRuntimeHelperDirectory.offered(in: plan.environment) == [f.helpers])
        #expect(plan.sandboxReadablePaths.contains(f.helpers))
        #expect(f.launchPlan(environment: ["PATH": f.basePath]).readingRuntimeHelpers().sandboxReadablePaths.isEmpty)
    }

    // MARK: - Removal

    @Test("Deleting a task or its workspace removes its helpers and no other task's")
    func deletionRemovesThem() throws {
        for deletesWorkspace in [false, true] {
            let f = try Fixture(); defer { f.cleanup() }
            let other = try Fixture(); defer { other.cleanup() }
            // Asked before the deletion: afterwards the path needs a workspace
            // that is gone, and reading it can end the run on macOS 15.
            let (helpers, kept) = (f.helpers, other.helpers)
            for path in [helpers, kept] { try TaskRuntimeHelperDirectory.write("#!/bin/sh\n", to: path + "/ssh") }
            let coordinator = TaskLifecycleCoordinator(modelContext: f.modelContext, taskQueue: TaskQueue(poolSize: 0))
            if deletesWorkspace {
                #expect(coordinator.deleteWorkspace(f.workspace, existingWorkspaces: [f.workspace]).persisted)
            } else {
                #expect(coordinator.deleteTask(f.task))
            }
            #expect(!FileManager.default.fileExists(atPath: helpers))
            #expect(FileManager.default.fileExists(atPath: kept))
        }
    }

    @Test("A copy of the task that is still there keeps the helpers both use", arguments: [false, true])
    func duplicateKeepsThem(deletesWorkspace: Bool) throws {
        let f = try Fixture(); defer { f.cleanup() }
        // Import, Duplicate: another workspace on the same folder, same task ids.
        let copy = Workspace(name: "Copy", primaryPath: f.root)
        f.modelContext.insert(copy)
        let twin = AgentTask(title: "Helpers", goal: "ssh box hostname", workspace: copy)
        twin.id = f.task.id
        f.modelContext.insert(twin)
        try f.modelContext.save()
        #expect(TaskRuntimeHelperDirectory.path(for: twin) == f.helpers)
        let helpers = f.helpers
        try TaskRuntimeHelperDirectory.write("#!/bin/sh\n", to: helpers + "/ssh")
        let coordinator = TaskLifecycleCoordinator(modelContext: f.modelContext, taskQueue: TaskQueue(poolSize: 0))
        if deletesWorkspace {
            #expect(coordinator.deleteWorkspace(copy, existingWorkspaces: [f.workspace, copy]).persisted)
        } else {
            #expect(coordinator.deleteTask(twin))
        }
        #expect(FileManager.default.isExecutableFile(atPath: helpers + "/ssh"))
        #expect(coordinator.deleteTask(f.task))
        #expect(!FileManager.default.fileExists(atPath: helpers))
    }

    @Test("The launch sweep removes only the folders of tasks known to be gone")
    func sweep() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("astra-helper-sweep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let uses: [WorkspaceContainerCleanup.TaskUse] = [.missing, .idle, .finished, .running, .unknown]
        var folders: [(path: String, id: UUID, use: WorkspaceContainerCleanup.TaskUse)] = []
        for use in uses {
            let id = UUID()
            let path = try #require(TaskRuntimeHelperDirectory.path(taskID: id, taskFolder: "/work/\(id)", root: base))
            try TaskRuntimeHelperDirectory.write("#!/bin/sh\n", to: path + "/ssh")
            folders.append((path, id, use))
        }
        let unrelated = base.appendingPathComponent("notes").path
        try TaskRuntimeHelperDirectory.create(unrelated)
        TaskRuntimeHelperDirectory.sweep(root: base) { id in folders.first { $0.id == id }?.use ?? .unknown }
        for folder in folders {
            #expect(FileManager.default.fileExists(atPath: folder.path) == (folder.use != .missing), "\(folder.use)")
        }
        #expect(FileManager.default.fileExists(atPath: unrelated))
    }

    // MARK: - Fixture

    @MainActor
    private struct Fixture {
        let container: ModelContainer
        let root: String
        let workspace: Workspace
        let task: AgentTask
        let basePath = "/usr/bin:/bin"

        var modelContext: ModelContext { container.mainContext }
        var taskFolder: String { TaskWorkspaceAccess(task: task).taskFolder }
        var helpers: String { TaskRuntimeHelperDirectory.path(for: task) ?? "" }

        init(runtime: AgentRuntimeID = .claudeCode) throws {
            container = try ModelContainer(
                for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
                configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
            )
            root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-helpers-\(UUID().uuidString)").path
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            workspace = Workspace(name: "Helpers", primaryPath: root)
            container.mainContext.insert(workspace)
            SSHConnectionManager.save(
                [SSHConnection(name: "box", host: "box.example.test", user: "agent", configAlias: "box")], workspacePath: root
            )
            task = AgentTask(title: "Helpers", goal: "ssh box hostname", workspace: workspace, runtime: runtime)
            container.mainContext.insert(task)
            try container.mainContext.save()
        }

        var context: AgentRuntimeProcessLaunchContext {
            AgentRuntimeProcessLaunchContext(
                prompt: "ssh box hostname", task: task, workspacePath: root, executablePath: "/bin/provider-not-present",
                providerHomeDirectory: root + "/home", permissionPolicy: .restricted, executionPolicy: .default,
                permissionManifest: nil, timeoutSeconds: 30
            )
        }

        func launchPlan(environment: [String: String]) -> AgentRuntimeProcessLaunchPlan {
            AgentRuntimeProcessLaunchPlan(
                runtime: .claudeCode, executablePath: "/bin/sh", arguments: ["-c", "true"], currentDirectory: root,
                environment: environment, browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false,
                providerDetectedFields: [:], commandPlannedFields: [:]
            )
        }

        func plan(
            mounts: [ExecutionEnvironmentMount], workspaceAccess: TaskExecutionResourceAccess = .exclusive
        ) -> Result<AgentRuntimeProcessLaunchPlan, DockerExecutionPlanningError> {
            DockerExecutionPlanner.plan(
                base: launchPlan(environment: ["PATH": basePath]),
                environment: WorkspaceExecutionEnvironment(
                    id: "image:test", kind: .dockerImage, displayName: "Test", image: "astra/test:latest", mounts: mounts
                ),
                task: task, runID: UUID(), workspaceAccess: workspaceAccess
            )
        }

        func cleanup() {
            TaskRuntimeHelperDirectory.remove([helpers])
            try? FileManager.default.removeItem(atPath: root)
        }
    }
}
