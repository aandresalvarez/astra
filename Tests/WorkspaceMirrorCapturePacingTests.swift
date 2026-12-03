import Foundation
import SwiftData
import Testing
import ASTRAModels
@testable import ASTRAPersistence

private final class PacedTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var value: Task<Void, Never>?
    func arm() { lock.withLock { armed = true } }
    func takeArmed() -> Bool { lock.withLock { defer { armed = false }; return armed } }
    func set(_ task: Task<Void, Never>?) { lock.withLock { value = task } }
    var task: Task<Void, Never>? { lock.withLock { value } }
}

private final class ProjectionClock: @unchecked Sendable {
    private let lock = NSLock()
    private var starts: [ContinuousClock.Instant] = []
    private var ends: [ContinuousClock.Instant] = []
    func start() -> Int { lock.withLock { starts.append(.now); return starts.count } }
    func end() { lock.withLock { ends.append(.now) } }
    var startTimes: [ContinuousClock.Instant] { lock.withLock { starts } }
    var endTimes: [ContinuousClock.Instant] { lock.withLock { ends } }
}

private actor ExplicitWriteLatch {
    private var entered = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func pause() async {
        entered = true
        if !released { await withCheckedContinuation { waiter = $0 } }
    }
    var hasEntered: Bool { entered }
    func release() { released = true; waiter?.resume(); waiter = nil }
}

/// The saved mirror copies its store at most once per interval. Each test
/// opts in through the task-local override, so other suites stay unpaced,
/// and drains only its own workspaces (never the process-wide queue).
private final class CaptureCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var attempts = 0
    private var failing = false
    struct Failure: Error {}
    var count: Int { lock.withLock { attempts } }
    func fail(_ value: Bool) { lock.withLock { failing = value } }
    func hook() throws {
        try lock.withLock {
            attempts += 1
            if failing { throw Failure() }
        }
    }
}

@MainActor
@Suite("Workspace mirror capture pacing", .serialized)
struct WorkspaceMirrorCapturePacingTests {
    private func fixture(workspaces names: [String] = ["A"]) throws -> (URL, ModelContainer, [Workspace]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-mirror-pacing-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let container = try ModelContainer(for: ASTRASchema.current,
            configurations: [ModelConfiguration(url: root.appendingPathComponent("source.store"))])
        container.mainContext.autosaveEnabled = false
        let workspaces = try names.map { name in
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let workspace = Workspace(name: "\(name) v0", primaryPath: folder.path)
            container.mainContext.insert(AgentTask(title: "\(name) task", goal: "Synthetic", workspace: workspace))
            return workspace
        }
        try container.mainContext.save()
        return (root, container, workspaces)
    }

    private func mirrorName(_ workspace: Workspace) throws -> String {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(WorkspaceConfigManager.WorkspaceConfig.self, from: Data(contentsOf:
            URL(fileURLWithPath: WorkspaceFileLayout.workspaceConfigFile(for: workspace.primaryPath)))).name
    }

    private func save(_ workspace: Workspace, name: String, reader: WorkspaceSavedAutoExport) throws -> Task<Void, Never>? {
        let context = try #require(workspace.modelContext)
        workspace.name = name
        try context.save()
        return WorkspacePersistenceCoordinator.enqueueSavedAutoExport(workspace: workspace,
            modelContext: context, reader: reader)
    }

    private func drain(_ workspaces: [Workspace], context: ModelContext) {
        context.rollback()
        for workspace in workspaces {
            WorkspacePersistenceCoordinator.flushPendingExportSynchronously(workspaceID: workspace.id, modelContext: context)
        }
    }

    @Test("Launch-only interval: the app paces at five minutes, tests stay unpaced")
    func intervals() {
        #expect(WorkspaceMirrorCapturePacing.appInterval == .seconds(300))
        #expect(WorkspaceMirrorCapturePacing.interval == .zero)
        WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(300)) {
            #expect(WorkspaceMirrorCapturePacing.interval == .seconds(300))
        }
    }

    @Test("Saves during the wait share one store copy and the last save reaches the mirror")
    func savesDuringWaitShareOneCopy() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        defer { drain(workspaces, context: container.mainContext); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(2)) {
            // The store's first request copies at once.
            await (try save(workspace, name: "v1", reader: reader))?.value
            #expect(try mirrorName(workspace) == "v1")
            #expect(await reader.savedMirrorStoreCopies == 1)
            var last: Task<Void, Never>?
            for version in 2...6 { last = try save(workspace, name: "v\(version)", reader: reader) }
            #expect(try mirrorName(workspace) == "v1", "Later saves wait for the next copy")
            #expect(WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
            await last?.value
            #expect(try mirrorName(workspace) == "v6")
            #expect(await reader.savedMirrorStoreCopies == 2, "Five saves, one copy")
            #expect(!WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
        }
    }

    @Test("One store copy serves every workspace saved in the window")
    func oneCopyServesEveryWorkspace() async throws {
        let (root, container, workspaces) = try fixture(workspaces: ["A", "B", "C"])
        defer { drain(workspaces, context: container.mainContext); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspaces[0], name: "A v1", reader: reader))?.value
            let tasks = try workspaces.map { try save($0, name: "\($0.name) saved", reader: reader) }
            for task in tasks { await task?.value }
            for workspace in workspaces { #expect(try mirrorName(workspace) == workspace.name) }
            #expect(await reader.savedMirrorStoreCopies == 2, "Three workspaces, one copy after the first")
        }
    }

    @Test("Quitting while a save waits writes it immediately")
    func terminationDrainDoesNotWait() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        defer { drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(300)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            let waiting = try save(workspace, name: "Saved before quit", reader: reader)
            #expect(try mirrorName(workspace) == "v1")
            #expect(WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
            // The same synchronous drain `flushAllPendingExports` runs at quit,
            // scoped to this workspace so parallel suites keep their queue.
            #expect(WorkspacePersistenceCoordinator.flushPendingExportSynchronously(
                workspaceID: workspace.id, modelContext: context) == 1)
            #expect(try mirrorName(workspace) == "Saved before quit")
            #expect(!WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
            let clock = ContinuousClock()
            let elapsed = await clock.measure { await waiting?.value }
            #expect(elapsed < .seconds(60), "The drained request stops waiting")
            #expect(try mirrorName(workspace) == "Saved before quit")
            #expect(await reader.savedMirrorStoreCopies == 1)
        }
    }

    @Test("An explicit mirror request does not wait for the batch")
    func explicitMirrorDoesNotWait() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        defer { drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(300)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            let waiting = try save(workspace, name: "Before deletion", reader: reader)
            let clock = ContinuousClock()
            var written = false
            let elapsed = await clock.measure {
                written = await WorkspacePersistenceCoordinator.exportSavedMirrorNow(workspace: workspace, modelContext: context)
            }
            #expect(written)
            #expect(elapsed < .seconds(60))
            #expect(try mirrorName(workspace) == "Before deletion")
            #expect(!WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id),
                    "The explicit write settles the request that was waiting")
            await waiting?.value
        }
    }

    @Test("An explicit write after a waiting save retires it, so the batch copies nothing")
    func explicitWriteRetiresWaitingRequest() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        defer { drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            let waiting = try save(workspace, name: "Explicit", reader: reader)
            let explicit = WorkspaceConfigManager.autoExport(workspace: workspace, modelContext: context) {
                WorkspaceConfigManager.export(workspace: workspace, modelContext: context)
            }
            #expect(await explicit?.value == true)
            #expect(try mirrorName(workspace) == "Explicit")
            #expect(!WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id),
                    "The explicit write settles the waiting request")
            await waiting?.value
            #expect(await reader.savedMirrorStoreCopies == 1, "No second copy after the explicit write")
        }
    }

    @Test("An explicit write taken before a waiting save does not retire it")
    func olderExplicitWriteKeepsWaitingRequest() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        defer { drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            // Reserved (and its snapshot taken) before the newer save.
            let ticket = WorkspaceAutoExportGate.shared.beginExport(for: workspace.id.uuidString)
            let waiting = try save(workspace, name: "Newer", reader: reader)
            WorkspacePersistenceCoordinator.autoExportDidWrite(ticket)
            #expect(WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
            await waiting?.value
            #expect(try mirrorName(workspace) == "Newer")
        }
    }

    @Test("A retire during the wait (an explicit mirror) is never overwritten by the waiting request")
    func retireDuringWaitIsNotOverwritten() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        defer { drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            let waiting = try save(workspace, name: "Saved", reader: reader)
            workspace.name = "Explicit"
            #expect(WorkspaceConfigManager.exportMirrorNow(workspace: workspace, modelContext: context))
            #expect(!WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id),
                    "A successful synchronous mirror settles the waiting request; quit owes nothing")
            await waiting?.value
            #expect(try mirrorName(workspace) == "Explicit")
            #expect(await reader.savedMirrorStoreCopies == 1)
        }
    }

    @Test("An explicit snapshot reserved during the wait is not overwritten when it writes after the deadline")
    func explicitWriteBlockedAcrossDeadlineWins() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        defer { drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        let latch = ExplicitWriteLatch()
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            let waiting = try save(workspace, name: "Saved", reader: reader)
            workspace.name = "Explicit"
            let explicit = WorkspaceConfigManager.autoExport(workspace: workspace, modelContext: context,
                writer: WorkspaceAutoExportWriter(beforeWrite: { await latch.pause() })) {
                WorkspaceConfigManager.export(workspace: workspace, modelContext: context)
            }
            while await !latch.hasEntered { try await Task.sleep(for: .milliseconds(10)) }
            await waiting?.value
            await latch.release()
            #expect(await explicit?.value == true)
            #expect(try mirrorName(workspace) == "Explicit", "The later explicit snapshot lands over the saved one")
            #expect(!WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
        }
    }

    @Test("A failed explicit snapshot reserved during the wait still lets the saved mirror land")
    func failedExplicitWriteKeepsSavedMirror() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        defer { drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        let latch = ExplicitWriteLatch()
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            let waiting = try save(workspace, name: "Saved", reader: reader)
            workspace.name = "Explicit"
            let explicit = WorkspaceConfigManager.autoExport(workspace: workspace, modelContext: context,
                writer: WorkspaceAutoExportWriter(beforeWrite: { await latch.pause() })) {
                WorkspaceConfigManager.export(workspace: workspace, modelContext: context)
            }
            while await !latch.hasEntered { try await Task.sleep(for: .milliseconds(10)) }
            await waiting?.value
            #expect(try mirrorName(workspace) == "Saved")
            #expect(!WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
            explicit?.cancel()
            await latch.release()
            #expect(await explicit?.value == false)
            #expect(try mirrorName(workspace) == "Saved")
        }
    }

    @Test("A synchronous mirror during the paced copy settles the request")
    func synchronousMirrorDuringCopySettlesRequest() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        defer { drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let box = PacedTaskBox()
        let workspaceID = workspace.id
        let reader = WorkspaceSavedAutoExport(beforeProjection: {
            guard box.takeArmed() else { return }
            await MainActor.run {
                let context = container.mainContext
                guard let workspace = try? context.fetch(FetchDescriptor<Workspace>(
                    predicate: #Predicate { $0.id == workspaceID })).first else { return }
                workspace.name = "Synchronous"
                _ = WorkspaceConfigManager.exportMirrorNow(workspace: workspace, modelContext: context)
            }
        })
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            box.arm()
            await (try save(workspace, name: "v2", reader: reader))?.value
            #expect(try mirrorName(workspace) == "Synchronous")
            #expect(!WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id),
                    "Quit owes nothing after the synchronous mirror")
        }
    }

    @Test("A failed synchronous mirror during the wait re-arms the saved request")
    func failedSynchronousMirrorRearms() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        defer { drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            _ = try save(workspace, name: "Saved", reader: reader)
            // A directory where the mirror file goes makes the write fail.
            let file = URL(fileURLWithPath: WorkspaceFileLayout.workspaceConfigFile(for: workspace.primaryPath))
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            #expect(!WorkspaceConfigManager.exportMirrorNow(workspace: workspace, modelContext: context))
            #expect(WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
            try FileManager.default.removeItem(at: file)
            await WorkspacePersistenceCoordinator.waitForPendingExport(workspaceID: workspace.id)
            #expect(try mirrorName(workspace) == "Saved")
            #expect(!WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
        }
    }

    @Test("A failed batch copy is shared, not retried by every member")
    func failedBatchCopyIsShared() async throws {
        let (root, container, workspaces) = try fixture(workspaces: ["A", "B", "C"])
        defer { drain(workspaces, context: container.mainContext); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        let counter = CaptureCounter()
        try await WorkspaceSavedExportSnapshot.$captureHook.withValue({ try counter.hook() }) {
            try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
                await (try save(workspaces[0], name: "A v1", reader: reader))?.value
                #expect(counter.count == 1)
                counter.fail(true)
                let tasks = try workspaces.map { try save($0, name: "\($0.name) saved", reader: reader) }
                for task in tasks { await task?.value }
                #expect(counter.count == 2, "Three members, one failed copy attempt")
                #expect(try mirrorName(workspaces[0]) == "A v1")
            }
        }
    }

    @Test("Quitting with several waiting workspaces copies the store once")
    func terminationDrainSharesOneCopy() async throws {
        let (root, container, workspaces) = try fixture(workspaces: ["A", "B", "C"])
        let context = container.mainContext
        defer { drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        let counter = CaptureCounter()
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(300)) {
            await (try save(workspaces[0], name: "A v1", reader: reader))?.value
            for workspace in workspaces { _ = try save(workspace, name: "\(workspace.name) quit", reader: reader) }
            let flushed = WorkspaceSavedExportSnapshot.$captureHook.withValue({ try counter.hook() }) {
                WorkspacePersistenceCoordinator.flushPendingExportsSynchronously(
                    workspaceIDs: Set(workspaces.map(\.id)), modelContext: context)
            }
            #expect(flushed == 3)
            #expect(counter.count == 1, "One copy serves every pending workspace at quit")
            for workspace in workspaces { #expect(try mirrorName(workspace) == workspace.name) }
        }
    }

    @Test("A mirror written from another context does not settle the saved request")
    func otherContextMirrorKeepsRequest() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        defer { drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        let other = ModelContext(container)
        let workspaceID = workspace.id
        let stale = try #require(try other.fetch(FetchDescriptor<Workspace>(
            predicate: #Predicate { $0.id == workspaceID })).first)
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            _ = try save(workspace, name: "Saved", reader: reader)
            #expect(WorkspaceConfigManager.exportMirrorNow(workspace: stale, modelContext: other))
            #expect(WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
            await WorkspacePersistenceCoordinator.waitForPendingExport(workspaceID: workspace.id)
            #expect(try mirrorName(workspace) == "Saved")
            #expect(!WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
        }
    }

    @Test("A newer unsaved mirror from another context is not overwritten by the saved request")
    func otherContextNewerMirrorWins() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        let other = ModelContext(container)
        other.autosaveEnabled = false
        defer { other.rollback(); drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        let workspaceID = workspace.id
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            let waiting = try save(workspace, name: "Saved", reader: reader)
            let newer = try #require(try other.fetch(FetchDescriptor<Workspace>(
                predicate: #Predicate { $0.id == workspaceID })).first)
            newer.name = "Explicit"
            #expect(WorkspaceConfigManager.exportMirrorNow(workspace: newer, modelContext: other))
            #expect(!WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
            await waiting?.value
            try await Task.sleep(for: .seconds(1.5))
            #expect(try mirrorName(workspace) == "Explicit")
        }
    }

    @Test("Unrelated unsaved edits in another context do not let its stale mirror settle the request")
    func otherDirtyContextStaleMirrorKeepsRequest() async throws {
        let (root, container, workspaces) = try fixture(workspaces: ["A", "B"])
        let workspace = workspaces[0]
        let context = container.mainContext
        let other = ModelContext(container)
        other.autosaveEnabled = false
        defer { other.rollback(); drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        let workspaceID = workspace.id, otherID = workspaces[1].id
        let stale = try #require(try other.fetch(FetchDescriptor<Workspace>(
            predicate: #Predicate { $0.id == workspaceID })).first)
        let unrelated = try #require(try other.fetch(FetchDescriptor<Workspace>(
            predicate: #Predicate { $0.id == otherID })).first)
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            _ = try save(workspace, name: "Saved", reader: reader)
            unrelated.name = "Unrelated draft"
            #expect(other.hasChanges && !stale.hasChanges)
            #expect(WorkspaceConfigManager.exportMirrorNow(workspace: stale, modelContext: other))
            #expect(WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
            await WorkspacePersistenceCoordinator.waitForPendingExport(workspaceID: workspace.id)
            #expect(try mirrorName(workspace) == "Saved")
        }
    }

    @Test("A stale asynchronous export from another context does not settle the saved request")
    func otherContextStaleAutoExportKeepsRequest() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        let other = ModelContext(container)
        other.autosaveEnabled = false
        defer { drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        let workspaceID = workspace.id
        let stale = try #require(try other.fetch(FetchDescriptor<Workspace>(
            predicate: #Predicate { $0.id == workspaceID })).first)
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            _ = try save(workspace, name: "Saved", reader: reader)
            let explicit = WorkspaceConfigManager.autoExport(workspace: stale, modelContext: other) {
                WorkspaceConfigManager.export(workspace: stale, modelContext: other)
            }
            #expect(await explicit?.value == true)
            #expect(WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
            await WorkspacePersistenceCoordinator.waitForPendingExport(workspaceID: workspace.id)
            #expect(try mirrorName(workspace) == "Saved")
        }
    }

    @Test("An unsaved child edit in another context counts as a newer explicit mirror")
    func otherContextChildEditWins() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        let other = ModelContext(container)
        other.autosaveEnabled = false
        defer { other.rollback(); drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        let workspaceID = workspace.id
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            let waiting = try save(workspace, name: "Saved", reader: reader)
            let copy = try #require(try other.fetch(FetchDescriptor<Workspace>(
                predicate: #Predicate { $0.id == workspaceID })).first)
            let task = try #require(copy.tasks.first)
            task.title = "Explicit task"
            #expect(!copy.hasChanges && other.hasChanges)
            #expect(WorkspaceConfigManager.exportMirrorNow(workspace: copy, modelContext: other))
            #expect(!WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
            await waiting?.value
            try await Task.sleep(for: .seconds(1.5))
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            let config = try decoder.decode(WorkspaceConfigManager.WorkspaceConfig.self, from: Data(contentsOf:
                URL(fileURLWithPath: WorkspaceFileLayout.workspaceConfigFile(for: workspace.primaryPath))))
            #expect(config.tasks?.map(\.title) == ["Explicit task"])
        }
    }

    @Test("A store removed during the wait is not read")
    func removedStoreDuringWaitIsSkipped() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        defer { try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            let waiting = try save(workspace, name: "Saved", reader: reader)
            let store = root.appendingPathComponent("source.store")
            try FileManager.default.moveItem(at: store, to: root.appendingPathComponent("moved.store"))
            await waiting?.value
            #expect(try mirrorName(workspace) == "v1")
            #expect(await reader.savedMirrorStoreCopies == 1)
            #expect(!WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
            withExtendedLifetime(context) {}
        }
    }

    @Test("The interval runs from when the previous copy finished, not when its batch closed")
    func intervalRunsFromPreviousFinish() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        defer { drain(workspaces, context: container.mainContext); try? FileManager.default.removeItem(at: root) }
        let clock = ProjectionClock()
        let reader = WorkspaceSavedAutoExport(beforeProjection: {
            // The first projection is slow; later ones are not.
            if clock.start() == 1 { try? await Task.sleep(for: .milliseconds(1_500)) }
            clock.end()
        })
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            let first = try save(workspace, name: "v1", reader: reader)
            try await Task.sleep(for: .milliseconds(300))
            let second = try save(workspace, name: "v2", reader: reader)
            await first?.value
            await second?.value
            #expect(try mirrorName(workspace) == "v2")
            let starts = clock.startTimes, ends = clock.endTimes
            try #require(starts.count == 2 && ends.count == 2)
            #expect(starts[1] - ends[0] >= .seconds(1), "The next copy waits a full interval after the slow one")
        }
    }

    @Test("Unsaved edits made during the wait never reach the mirror")
    func unsavedEditsStayOut() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        defer { drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let reader = WorkspaceSavedAutoExport()
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            let waiting = try save(workspace, name: "Saved", reader: reader)
            workspace.name = "Unsaved"
            await waiting?.value
            #expect(try mirrorName(workspace) == "Saved")
            #expect(context.hasChanges)
        }
    }

    @Test("A save made while the batch copies joins the next copy")
    func saveDuringCopyJoinsNextCopy() async throws {
        let (root, container, workspaces) = try fixture()
        let workspace = workspaces[0]
        let context = container.mainContext
        defer { drain(workspaces, context: context); try? FileManager.default.removeItem(at: root) }
        let box = PacedTaskBox()
        let workspaceID = workspace.id
        let reader = WorkspaceSavedAutoExport(beforeProjection: {
            guard box.takeArmed() else { return }
            await MainActor.run {
                let context = container.mainContext
                guard let workspace = try? context.fetch(FetchDescriptor<Workspace>(
                    predicate: #Predicate { $0.id == workspaceID })).first else { return }
                workspace.name = "Saved during copy"
                try? context.save()
                box.set(WorkspacePersistenceCoordinator.enqueueSavedAutoExport(workspace: workspace,
                    modelContext: context, reader: WorkspaceSavedAutoExport()))
            }
        })
        try await WorkspaceMirrorCapturePacing.$intervalOverride.withValue(.seconds(1)) {
            await (try save(workspace, name: "v1", reader: reader))?.value
            box.arm()
            await (try save(workspace, name: "v2", reader: reader))?.value
            let next = try #require(box.task)
            await next.value
            #expect(try mirrorName(workspace) == "Saved during copy")
            #expect(!WorkspacePersistenceCoordinator.pendingExportWorkspaceIDs.contains(workspace.id))
        }
    }
}
