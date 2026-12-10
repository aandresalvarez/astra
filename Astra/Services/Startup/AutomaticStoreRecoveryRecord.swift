import Foundation
import ASTRAPersistence

/// When ASTRA last set a store aside and started a new one by itself, kept
/// beside the stores so every later launch sees it
/// (`PersistentStoreAutomaticNewStorePolicy`). Diagnostic content only; a
/// record that can't be read counts as none.
enum AutomaticStoreRecoveryRecord {
    struct Entry: Codable, Equatable {
        let recordedAt: Date
        let previousStorePath: String
        let reason: String
    }

    static var defaultURL: URL {
        WorkspaceRecoveryService.storeGenerationDirectory.appendingPathComponent("automatic-store-recovery.json")
    }

    static func last(at url: URL = defaultURL) -> Entry? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Entry.self, from: data)
    }

    /// Written before the new store is made, so an attempt that dies midway
    /// still counts.
    @discardableResult
    static func record(_ entry: Entry, at url: URL = defaultURL) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(entry).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
