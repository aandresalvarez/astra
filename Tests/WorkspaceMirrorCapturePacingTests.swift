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

/// The saved mirror copies its store at most once per interval. Each test
/// opts in through the task-local override, so other suites stay unpaced,
/// and drains only its own workspaces (never the process-wide queue).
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
