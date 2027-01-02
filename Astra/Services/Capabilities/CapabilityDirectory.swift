import Combine
import Foundation
import Observation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Every capability of this Mac with its connections and where each is on:
/// what the capability pages show. One for the whole app. It follows the
/// events a save already sends, so no view tells it to refresh.
@MainActor
@Observable
final class CapabilityDirectory {
    private(set) var entries: [CapabilityEntry]
    private(set) var isLoaded: Bool

    @ObservationIgnored private let checks: CapabilityConnectionCheckStore
    @ObservationIgnored private let readCatalog: @Sendable () -> CapabilityDirectoryCatalog
    @ObservationIgnored private var modelContext: ModelContext?
    @ObservationIgnored private var subscriptions: Set<AnyCancellable> = []
    @ObservationIgnored private var catalog: CapabilityDirectoryCatalog?
    /// The files are read again only when they may have changed.
    @ObservationIgnored private var wantsCatalog = true
    @ObservationIgnored private var isStale = false
    @ObservationIgnored private var loading: Task<Void, Never>?

    init(
        entries: [CapabilityEntry] = [], isLoaded: Bool = false, checks: CapabilityConnectionCheckStore? = nil,
        readCatalog: @escaping @Sendable () -> CapabilityDirectoryCatalog = {
            CapabilityDirectoryCatalog.read(library: CapabilityLibrary(), sourceStore: PluginSourceStore())
        }
    ) {
        self.entries = entries
        self.isLoaded = isLoaded
        self.checks = checks ?? .shared
        self.readCatalog = readCatalog
    }

    func start(modelContext: ModelContext) {
        guard self.modelContext == nil else { return }
        self.modelContext = modelContext
        // Delivered in a later pass: a save sends its event before the
        // window's own context has caught up with it.
        let center = NotificationCenter.default
        for (name, readsFiles) in [(Notification.Name.capabilityCatalogPersistenceChanged, false),
                                   (.capabilityApprovalsChanged, true), (.capabilityPackagesChanged, true)] {
            center.publisher(for: name).receive(on: DispatchQueue.main).sink { [weak self] _ in
                MainActor.assumeIsolated { self?.load(readingFiles: readsFiles) }
            }.store(in: &subscriptions)
        }
        checks.onChange = { [weak self] connection, check in self?.show(check, of: connection) }
        load(readingFiles: true)
    }

    /// Reads everything again. Several calls become one load.
    func reload() { load(readingFiles: true) }

    /// A workspace is new or gone, has another name or tile, or was archived or
    /// restored.
    func workspacesChanged() { load(readingFiles: false) }

    func entry(_ packageID: String) -> CapabilityEntry? { entries.first { $0.id == packageID } }

    func connection(_ id: UUID) -> CapabilityConnection? {
        entries.lazy.flatMap(\.connections).first { $0.id == id }
    }

    /// For tests: returns when no load is waiting or running.
    func settle() async {
        while let loading { await loading.value }
    }

    // MARK: - Private

    private func load(readingFiles: Bool) {
        guard modelContext != nil else { return }
        wantsCatalog = wantsCatalog || readingFiles
        isStale = true
        guard loading == nil else { return }
        loading = Task { [weak self] in await self?.run() }
    }

    private func run() async {
        while isStale {
            isStale = false
            if wantsCatalog || catalog == nil {
                wantsCatalog = false
                let read = readCatalog
                catalog = await Task.detached(priority: .userInitiated) { read() }.value
                // Something changed while the files were read: read the model
                // once, at the end.
                if isStale { continue }
            }
            guard let modelContext, let catalog else { break }
            do {
                let read = try CapabilityDirectoryBuilder.entries(catalog, checks: checks.all(), modelContext: modelContext)
                if read != entries { entries = read }
                if !isLoaded { isLoaded = true }
            } catch {
                // What is shown stays; the next event reads again.
                AppLogger.audit(.capabilityEnabled, category: "Capabilities", fields: [
                    "source": "capability_directory", "result": "read_failed", "error_type": String(describing: type(of: error))
                ], level: .error)
            }
        }
        loading = nil
    }

    private func show(_ check: CapabilityConnectionCheck?, of connection: UUID) {
        for index in entries.indices {
            for place in entries[index].connections.indices where entries[index].connections[place].id == connection {
                entries[index].connections[place].lastCheck = check
            }
        }
    }
}
