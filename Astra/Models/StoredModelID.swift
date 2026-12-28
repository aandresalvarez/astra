import Foundation
import SwiftData

/// The identity of a saved row as ASTRA writes it down: in a request's launch
/// policy, a runtime receipt, a workspace decision.
///
/// A `PersistentIdentifier` read back from JSON is not the live one it was
/// written from. Both name the same row of the same store, and their JSON is
/// the same, but macOS 15 answers `false` when they are compared, and macOS 27
/// answers `true` while hashing them differently. A sent task's own request
/// was therefore not recognised on macOS 15, and the task never started.
///
/// This type holds the read-back form whichever way it was made, and two of
/// those compare and hash by content on every macOS. A stored owner has this
/// type so that comparing it with a live identifier does not compile. It
/// encodes exactly as the identifier does: saved files are unchanged.
public struct StoredModelID: Codable, Hashable, Sendable {
    /// The read-back form, for a lookup that takes an identifier. Never
    /// compare it: compare the `StoredModelID`s.
    public let lookupID: PersistentIdentifier

    public init(_ modelID: PersistentIdentifier) {
        guard let data = try? JSONEncoder().encode(modelID),
              let readBack = try? JSONDecoder().decode(PersistentIdentifier.self, from: data) else {
            lookupID = modelID
            return
        }
        lookupID = readBack
    }

    public init(from decoder: any Decoder) throws {
        lookupID = try decoder.singleValueContainer().decode(PersistentIdentifier.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(lookupID)
    }
}

public extension PersistentModel {
    /// This row's identity, to compare with one that was stored.
    var storedModelID: StoredModelID { StoredModelID(persistentModelID) }
}
