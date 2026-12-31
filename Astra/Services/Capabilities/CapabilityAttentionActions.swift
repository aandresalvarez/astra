import Foundation
import Network
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// What the repair does outside of its own state: programs, the Keychain, the
/// service, the network. Tests give their own.
struct CapabilityAttentionActions {
    /// The coordinator that opens Terminal or a page and then asks again until
    /// it works. One for each repair, so that one can be cancelled alone.
    var makeCoordinator: @MainActor (
        _ run: @escaping @MainActor (RepairAction) -> RepairActionRunner.Outcome
    ) -> PluginRepairCoordinator = { PluginRepairCoordinator(run: $0) }
    var run: @MainActor (RepairAction) -> RepairActionRunner.Outcome = { RepairActionRunner.run($0) }
    /// One check, for a repair that has nothing to run.
    var check: @Sendable (RepairAction) async -> Bool = { await PluginRepairCoordinator.liveCheck($0) }
    var saveKeys: @MainActor ([String: String], UUID, ModelContext) throws -> Void = {
        try CapabilityCatalogActionService().saveKeys($0, of: $1, modelContext: $2)
    }
    var checkConnection: @MainActor (UUID, ModelContext) async -> CapabilityConnectionCheck = {
        await CapabilityCatalogActionService().checkConnection($0, modelContext: $1)
    }
    var isOnline: @Sendable () async -> Bool = { await CapabilityNetworkCheck.isOnline() }
    var store: @Sendable () -> SecretStore = { KeychainSecretStore() }
    var library: @Sendable () async -> CapabilityAttentionProbe.Library = { await .load() }
    var now: @Sendable () -> Date = { Date() }
    /// How long "works again" stays.
    var showsRepaired: Duration = .seconds(3)

    nonisolated init() {}
}

/// Whether this Mac has a network now.
enum CapabilityNetworkCheck {
    static func isOnline() async -> Bool {
        let monitor = NWPathMonitor()
        let paths = AsyncStream<Bool> { continuation in
            monitor.pathUpdateHandler = { path in
                continuation.yield(path.status == .satisfied)
                continuation.finish()
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue.global(qos: .utility))
        }
        for await isOnline in paths { return isOnline }
        // Cancelled before the first answer. Uncertain is never a problem.
        return false
    }
}
