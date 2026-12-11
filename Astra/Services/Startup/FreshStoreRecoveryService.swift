import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Opens a new, validated, empty store and makes it the active one without
/// modifying or deleting the current store, which stays where it is for a
/// later "Choose Another Store…" or inspection. The next launch rebuilds the
/// workspaces from their folder mirrors (`WorkspaceMirrorRegistry` lives
/// outside the store for exactly this). Only a blocked start offers it, only
/// to the process holding the store lease, and only after the person confirms.
@MainActor
enum FreshStoreRecoveryService {
    enum RecoveryError: LocalizedError, Equatable {
        case channelMismatch
        case integrityValidationFailed

        var errorDescription: String? {
            switch self {
            case .channelMismatch:
                "This ASTRA build belongs to a different channel than the store it would replace."
            case .integrityValidationFailed:
                "The new store failed SQLite integrity validation."
            }
        }
    }

    @discardableResult
    static func createAndActivateFreshStore(
        buildChannel: String = AppBuildInfo.current.channelRawValue,
        effectiveChannel: AppChannel = .current,
        makeRecoveryURL: () throws -> URL = WorkspaceRecoveryService.makeRecoveryStoreURL,
        createContainer: (URL) throws -> Void = { url in
            _ = try ModelContainer(
                for: ASTRASchema.current,
                migrationPlan: ASTRAMigrationPlan.self,
                configurations: [ModelConfiguration(url: url)]
            )
        },
        validateIntegrity: (URL) -> Bool = WorkspaceRecoveryService.sqliteIntegrityIsValid,
        activateStore: (URL) throws -> Void = { url in
            try WorkspaceRecoveryService.activateRecoveryStore(
                at: url,
                compatibility: AstraStoreStartupCoordinator.compatibilityMetadata(appInfo: .current)
            )
        }
    ) throws -> URL {
        // A binary linked for another channel would put its store under the
        // wrong channel's folder.
        guard AppChannel(rawValue: buildChannel) == effectiveChannel else {
            throw RecoveryError.channelMismatch
        }

        let recoveryURL = try makeRecoveryURL()
        try createContainer(recoveryURL)
        guard validateIntegrity(recoveryURL) else {
            throw RecoveryError.integrityValidationFailed
        }
        try activateStore(recoveryURL)
        AppLogger.audit(.dataStoreRecovered, category: "App", fields: [
            "result": "fresh_store_activated",
            "channel": buildChannel,
            "store_generation": WorkspaceRecoveryService.storeGeneration
        ], level: .warning)
        return recoveryURL
    }
}
