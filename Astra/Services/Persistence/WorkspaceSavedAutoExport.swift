import Foundation
import SwiftData
import ASTRACore
import ASTRAModels

/// A queued projection does not own the store. Resolve this weak reference only
/// when the reader actor starts work, so a busy export queue cannot prolong a
/// closed owner's main context and autosave timer. Swift weak access is atomic;
/// the resolved ModelContainer itself is Sendable.
final class WorkspaceSavedExportSource: @unchecked Sendable {
    private struct FileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
        let created: Date?
    }
    private weak var container: ModelContainer?
    // A path may later name a different store. Keep only immutable file
    // identities, without retaining the original context or container.
    private let files: [URL: FileIdentity]?

    init(_ container: ModelContainer) {
        self.container = container
        files = try? Self.identities(container)
    }

    func resolve(workspaceID: String = "none") -> ModelContainer? {
        guard let container else { return nil }
        guard let files, let current = try? Self.identities(container), files == current else {
            AuditLoggingSeam.required.audit(.workspaceExported, category: "Persistence", fields: [
                "result": "auto_export_skipped", "reason": "backing_store_removed_or_replaced",
                "workspace_id": workspaceID
            ], level: .debug)
            return nil
        }
        return container
    }

    private static func identities(_ container: ModelContainer) throws -> [URL: FileIdentity] {
        var result: [URL: FileIdentity] = [:]
        for configuration in container.configurations where !configuration.isStoredInMemoryOnly {
            let attributes = try FileManager.default.attributesOfItem(
                atPath: configuration.url.resolvingSymlinksInPath().path)
            guard let device = attributes[.systemNumber] as? NSNumber,
                  let inode = attributes[.systemFileNumber] as? NSNumber else { throw CocoaError(.fileReadUnknown) }
            result[configuration.url] = FileIdentity(device: device.uint64Value, inode: inode.uint64Value,
                created: attributes[.creationDate] as? Date)
        }
        return result
    }

}

/// A serialized, read-only projection of an immutable saved-store snapshot.
/// No managed model or context crosses actors. The temporary SQLite copy is
/// discarded after projection; SwiftData remains the durable authority.
actor WorkspaceSavedAutoExport {
    // Opt-in ownership observation only. Observers must keep weak references;
    // no diagnostic state participates in export admission or publication.
    @TaskLocal static var observeReader: (@Sendable (ModelContainer, ModelContext) -> Void)?
    static let shared = WorkspaceSavedAutoExport()
    private let beforeProjection: (@Sendable () async -> Void)?

    init(beforeProjection: (@Sendable () async -> Void)? = nil) { self.beforeProjection = beforeProjection }

    struct Prepared: Sendable {
        let config: WorkspaceConfigManager.WorkspaceConfig
        let ranOnMainThread: Bool
    }

    func export(source: WorkspaceSavedExportSource, workspaceID: UUID, url: URL,
                ticket: WorkspaceAutoExportGate.Ticket) async -> Bool {
        // End the strong container scope before waiting for the JSON writer.
        // A congested writer queue only needs the value snapshot, not a live
        // store or its main context's autosave timer.
        guard let prepared = await prepareForExport(source: source, workspaceID: workspaceID,
            url: url, ticket: ticket) else { return false }
        return await WorkspaceAutoExportWriter.shared.write(prepared.config, to: url,
            workspaceID: workspaceID.uuidString, ticket: ticket)
    }

    func prepare(container: ModelContainer, workspaceID: UUID) async throws -> Prepared? {
        if container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
            // Preview/test stores have no SQLite snapshot. Serialize their
            // read with the main-actor edits instead of racing lazy faults.
            return try await MainActor.run { try Self.prepareRows(container: container, workspaceID: workspaceID) }
        }
        return try WorkspaceSavedExportSnapshot.read(container: container, workspaceID: workspaceID.uuidString) {
            guard !Task.isCancelled else { return nil }
            return try Self.prepareRows(container: $0, workspaceID: workspaceID)
        }
    }

    func captureCleanupStore(container: ModelContainer, workspaceID: String) throws -> WorkspaceSavedExportSnapshot.CapturedStore {
        try Task.checkCancellation()
        return try WorkspaceSavedExportSnapshot.capture(container: container, workspaceID: workspaceID)
    }

    func prepareCleanupWorkspace(captured: WorkspaceSavedExportSnapshot.CapturedStore, workspaceID: UUID) -> Prepared? {
        do {
            try Task.checkCancellation()
            return try captured.read { try Self.prepareRows(container: $0, workspaceID: workspaceID) }
        } catch {
            AuditLoggingSeam.required.audit(.workspaceExported, category: "Persistence", fields: [
                "result": "auto_export_failed", "operation": "cleanup_mirror_projection",
                "workspace_id": workspaceID.uuidString, "error_type": String(describing: type(of: error))
            ].merging(PersistentStoreOpenFailurePolicy.diagnosticFields(for: error)) { current, _ in current }, level: .error)
            return nil
        }
    }

    /// A failed quit-time save must not mirror the source context's unsaved
    /// edits. Termination may synchronously read only its committed authority.
    /// `captured` lets one quit-time drain share a store copy across every
    /// pending workspace; the caller takes it after all their saves.
    @MainActor static func prepareForTermination(container: ModelContainer, workspaceID: UUID,
        captured: (() throws -> WorkspaceSavedExportSnapshot.CapturedStore)? = nil) throws -> Prepared? {
        if container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
            return try prepareRows(container: container, workspaceID: workspaceID)
        }
        let store = try captured?() ?? WorkspaceSavedExportSnapshot.capture(container: container,
            workspaceID: workspaceID.uuidString)
        return try store.read { try prepareRows(container: $0, workspaceID: workspaceID) }
    }

    nonisolated private static func prepareRows(container: ModelContainer, workspaceID: UUID) throws -> Prepared? {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        observeReader?(container, context)
        let descriptor = FetchDescriptor<Workspace>(predicate: #Predicate { $0.id == workspaceID })
        guard let workspace = try context.fetch(descriptor).first else { return nil }
        // No suspension while the context and its managed models are alive.
        return WorkspacePersistenceWork.measure("mirror_snapshot", workspaceID: workspaceID.uuidString) {
            guard let config = WorkspaceConfigManager.export(workspace: workspace, modelContext: context) else { return nil }
            return Prepared(config: config, ranOnMainThread: Thread.isMainThread)
        }
    }

    @discardableResult
    func export(container: ModelContainer, workspaceID: UUID, url: URL,
                ticket: WorkspaceAutoExportGate.Ticket) async -> Bool {
        await export(source: WorkspaceSavedExportSource(container), workspaceID: workspaceID, url: url, ticket: ticket)
    }

    func prepareForExport(source: WorkspaceSavedExportSource, workspaceID: UUID, url: URL,
                          ticket: WorkspaceAutoExportGate.Ticket) async -> Prepared? {
        await prepareForExport(source: source, workspaceID: workspaceID, url: url,
            isCurrent: { WorkspaceAutoExportGate.shared.isCurrent(ticket) })
    }

    func prepareForExport(source: WorkspaceSavedExportSource, workspaceID: UUID, url: URL,
                          readTicket: WorkspaceAutoExportGate.ReadTicket) async -> Prepared? {
        await prepareForExport(source: source, workspaceID: workspaceID, url: url,
            isCurrent: { WorkspaceAutoExportGate.shared.isCurrent(readTicket) })
    }

    /// A paced request may reuse its batch's store copy, but only one that
    /// started after this request reserved its read: the copy then holds every
    /// save the request owes, and sealing still rejects any later save that
    /// affects this workspace.
    struct BatchRead: Sendable {
        let id: UUID
        let readReservedAt: UInt64
    }

    // A failed copy is shared too: the other members must not retry the
    // whole-store copy while storage is failing.
    private var batchCaptures: [UUID: (store: Result<WorkspaceSavedExportSnapshot.CapturedStore, Error>,
                                       startedAt: UInt64)] = [:]
    /// Store copies made for saved-mirror requests, for pacing evidence.
    private(set) var savedMirrorStoreCopies = 0

    func discardCapture(batch: UUID) { batchCaptures[batch] = nil }

    private func captureStore(container: ModelContainer, workspaceID: String,
                              batch: BatchRead?) throws -> WorkspaceSavedExportSnapshot.CapturedStore {
        if let batch, let cached = batchCaptures[batch.id], cached.startedAt > batch.readReservedAt {
            return try cached.store.get()
        }
        let startedAt = DispatchTime.now().uptimeNanoseconds
        savedMirrorStoreCopies += 1
        let captured = Result { try WorkspaceSavedExportSnapshot.capture(container: container, workspaceID: workspaceID) }
        if let batch { batchCaptures[batch.id] = (captured, startedAt) }
        return try captured.get()
    }

    func prepareForExport(source: WorkspaceSavedExportSource, workspaceID: UUID, url: URL,
                          lease: WorkspaceSavedExportLease, batch: BatchRead? = nil) async -> Prepared? {
        await prepareForExport(source: source, workspaceID: workspaceID, url: url,
            isCurrent: { lease.isCurrent }, read: { container in
                if container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
                    return try await MainActor.run {
                        guard lease.seal() else { return nil }
                        return try Self.prepareRows(container: container, workspaceID: workspaceID)
                    }
                }
                // Keep the expensive copy and traversal on this serialized
                // actor. Only sealing yields to the source context's actor.
                let captured = try self.captureStore(container: container,
                    workspaceID: workspaceID.uuidString, batch: batch)
                guard await MainActor.run(body: {
                    source.resolve(workspaceID: workspaceID.uuidString) != nil && lease.seal()
                }) else { return nil }
                if let beforeProjection = self.beforeProjection { await beforeProjection() }
                guard !Task.isCancelled, lease.isCurrent else { return nil }
                return try captured.read { try Self.prepareRows(container: $0, workspaceID: workspaceID) }
            })
    }

    private func prepareForExport(source: WorkspaceSavedExportSource, workspaceID: UUID, url: URL,
                                  isCurrent: @Sendable () -> Bool,
                                  read: ((ModelContainer) async throws -> Prepared?)? = nil) async -> Prepared? {
        // Coalesce queued requests before paying to fault the workspace graph.
        guard !Task.isCancelled, isCurrent(),
              let container = source.resolve(workspaceID: workspaceID.uuidString) else { return nil }
        // Source resolution also rejects a removed/replaced backing file.
        do {
            let prepared: Prepared?
            if let read { prepared = try await read(container) }
            else { prepared = try await prepare(container: container, workspaceID: workspaceID) }
            guard let prepared, !Task.isCancelled,
                  isCurrent() else { return nil }
            // A path move saved by a caller that did not request a new mirror
            // must not write the new workspace config into the old folder.
            let savedURL = URL(fileURLWithPath: WorkspaceFileLayout.workspaceConfigFile(for: prepared.config.primaryPath))
            // Compare paths: a URL made while a directory sat at the path
            // carries a directory flag and is never == to the file URL.
            guard savedURL.standardizedFileURL.path == url.standardizedFileURL.path else { return nil }
            return prepared
        } catch {
            AuditLoggingSeam.required.audit(.workspaceExported, category: "Persistence", fields: [
                "result": "auto_export_failed", "operation": "saved_mirror_snapshot",
                "workspace_id": workspaceID.uuidString, "error_type": String(describing: type(of: error))
            ], level: .error)
            return nil
        }
    }
}
