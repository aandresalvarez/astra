import AppKit
import Foundation
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

@MainActor
@Suite("Changes that are saved but not finished", .serialized)
struct PluginStateRecoverySectionTests {
    /// A container that goes away while a hosted view still reads it stops the
    /// whole test process.
    private static var retained: [ModelContainer] = []

    /// A change of one workspace that is saved, and whose copy in the folder of
    /// the workspace is not written.
    private struct Waiting {
        let context: ModelContext
        let workspace: Workspace
        let scratch: URL
        let service: CapabilityCatalogActionService
        let receipt: UUID

        var folder: String { workspace.primaryPath }
    }

    private static func waiting(isPending: Bool = true) throws -> Waiting {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        retained.append(container)
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("plugin-state-recovery-\(UUID().uuidString)", isDirectory: true)
        let workspace = Workspace(name: "Example reports", primaryPath: scratch.appendingPathComponent("Reports").path)
        container.mainContext.insert(workspace)
        let receipt = PluginOperationReceipt(kind: .configure, pluginIDs: ["jira-workflow"], workspaceIDs: [workspace.id])
        if isPending { container.mainContext.insert(receipt) }
        try container.mainContext.save()
        let service = CapabilityCatalogActionService(
            library: CapabilityLibrary(directory: scratch.appendingPathComponent("Capabilities", isDirectory: true)),
            sourceStore: PluginSourceStore(root: scratch.appendingPathComponent("Sources", isDirectory: true))
        )
        return Waiting(
            context: container.mainContext, workspace: workspace, scratch: scratch, service: service, receipt: receipt.id
        )
    }

    private static func remove(_ scratch: URL) { try? FileManager.default.removeItem(at: scratch) }

    /// Another suite can hold the lock of the library for a moment.
    private static func finish(_ item: PluginStateRecovery.Item, in list: PluginStateRecoveryList) -> Bool {
        for _ in 0..<200 {
            if list.finish(item) { return true }
            turnRunLoop()
        }
        return false
    }

    private static func turnRunLoop() { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }

    @Test("What cannot be finished stays, and the page says which folder is in the way")
    func missingFolder() throws {
        let env = try Self.waiting()
        defer { Self.remove(env.scratch) }
        var errors: [String] = []
        let list = PluginStateRecoveryList(isForPages: true, service: env.service)
        list.start(modelContext: env.context) { errors.append($0) }
        let item = try #require(list.items.first)
        #expect(item.id == env.receipt && !list.isEmpty)

        #expect(!list.finish(item))
        #expect(list.items == [item])
        #expect(errors.last?.contains("folder of Example reports") == true)

        try FileManager.default.createDirectory(atPath: env.folder, withIntermediateDirectories: true)
        #expect(Self.finish(item, in: list))
        #expect(list.items.isEmpty)
    }

    @Test("Manage Capabilities keeps its own words")
    func wordsOfManageCapabilities() throws {
        let env = try Self.waiting()
        defer { Self.remove(env.scratch) }
        var errors: [String] = []
        let list = PluginStateRecoveryList(service: env.service)
        list.start(modelContext: env.context) { errors.append($0) }
        let item = try #require(list.items.first)
        #expect(list.text(for: item) == item.message)
        #expect(!list.finish(item))
        #expect(errors.last == PluginOperationProblem.savedRecoveryPending(env.receipt).localizedDescription)
        #expect(!list.filesWait)
    }

    @Test("It loads by itself, also when nothing was there to show yet")
    func loadsByItself() async throws {
        let env = try Self.waiting()
        defer { Self.remove(env.scratch) }
        let list = PluginStateRecoveryList(service: env.service)
        let host = NSHostingView(rootView: VStack(spacing: 12) {
            PluginStateRecoverySection(list: list, onChanged: {}, onError: { _ in })
        }.modelContainer(env.context.container))
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 500, height: 200), styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        for _ in 0..<2_000 where list.items.isEmpty {
            Self.turnRunLoop()
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(list.items.map(\.id) == [env.receipt])
    }

    @Test("It takes no space while nothing waits")
    func noSpace() throws {
        let env = try Self.waiting(isPending: false)
        defer { Self.remove(env.scratch) }
        let list = PluginStateRecoveryList(service: env.service)
        list.start(modelContext: env.context) { _ in }
        func height(_ view: some View) -> CGFloat {
            NSHostingView(rootView: view.modelContainer(env.context.container)).fittingSize.height
        }
        let without = height(VStack(spacing: 12) { Text("A"); Text("B") })
        let with = height(VStack(spacing: 12) {
            Text("A")
            PluginStateRecoverySection(list: list, onChanged: {}, onError: { _ in })
            Text("B")
        })
        #expect(with == without)
    }

    @Test("A change to files that is not finished has a button too, and it finishes the change")
    func files() async throws {
        let env = try PluginSourceDefinitionOperationTests.Fixture()
        Self.retained.append(env.context.container)
        defer { env.disk.removeFiles() }
        let (plugin, coordinator) = try env.offered(version: "1.0.0")
        _ = try env.service.importReviewed(plugin, workspace: env.workspace, modelContext: env.context, coordinator: coordinator)
        let installed = try #require(env.library.installedPackage(id: env.id))
        WorkspaceCapabilityActivation.mutate(env.workspace) { $0.capabilityIDs.append(installed.id) }
        WorkspaceCapabilityActivation.recordAccepted(
            pluginID: installed.id, version: installed.version, digest: PluginDefinitionDigest.content(of: installed),
            in: env.workspace
        )
        let activation = try #require(WorkspaceCapabilityActivation.activation(for: installed.id, in: env.workspace))
        WorkspaceCapabilityActivation.setKnownComponents(PluginRuntimeProjection.componentIDs(of: installed), on: activation)
        try env.context.save()
        _ = try env.library.removePackage(id: installed.id, trustedBuiltInIDs: [])
        // A file in the place of the folder, so the copy cannot be written.
        let support = URL(fileURLWithPath: WorkspaceFileLayout.supportDirectory(for: env.workspace.primaryPath))
        try Data("In the way".utf8).write(to: support)
        #expect(throws: PluginOperationProblem.self) { _ = try env.importLocal(installed) }

        var errors: [String] = []
        let list = PluginStateRecoveryList(isForPages: true, service: env.service)
        list.start(modelContext: env.context) { errors.append($0) }
        for _ in 0..<2_000 where !list.filesWait { try await Task.sleep(for: .milliseconds(1)) }
        #expect(list.filesWait && list.items.isEmpty && !list.isEmpty)

        #expect(!list.finishFiles())
        #expect(list.filesWait)
        #expect(errors.last?.contains(env.workspace.name) == true)

        try FileManager.default.removeItem(at: support)
        for _ in 0..<200 where !list.finishFiles() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!list.filesWait)
        #expect(await !env.service.fileRecoveryIsPending(modelContext: env.context))
    }
}
