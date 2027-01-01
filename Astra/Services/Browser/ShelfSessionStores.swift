import Combine
import Foundation
import SwiftData

/// The open documents of a window. Each workspace has its own, and a window
/// without a workspace has one more.
@MainActor
final class ShelfMarkdownSessionStore: ObservableObject {
    private let unscopedSession = ShelfMarkdownSession()
    private var workspaceSessions: [ShelfFilesOwner: ShelfMarkdownSession] = [:]

    func session(forWorkspaceID workspaceID: UUID?, ownerID: PersistentIdentifier? = nil) -> ShelfMarkdownSession {
        guard let workspaceID else { return unscopedSession }
        let owner = ShelfFilesOwner(id: workspaceID, ownerID: ownerID)
        if let session = workspaceSessions[owner] { return session }
        let session = ShelfMarkdownSession()
        workspaceSessions[owner] = session
        return session
    }

    func releaseSession(forWorkspaceID workspaceID: UUID, ownerID: PersistentIdentifier? = nil) {
        let session = workspaceSessions.removeValue(forKey: ShelfFilesOwner(id: workspaceID, ownerID: ownerID))
        session?.cancelPendingDocumentLoad()
        // Quitting must not ask about a workspace that is gone.
        session?.discardUnsavedText()
    }

    /// Every session of the window, for the question before it closes.
    var openSessions: [ShelfMarkdownSession] {
        [unscopedSession] + workspaceSessions.values
    }

    /// Nil when nothing was opened there. Unlike `session(forWorkspaceID:)` it makes none.
    func openSession(forWorkspaceID workspaceID: UUID, ownerID: PersistentIdentifier?) -> ShelfMarkdownSession? {
        workspaceSessions[ShelfFilesOwner(id: workspaceID, ownerID: ownerID)]
    }

    var workspaceSessionCountForTesting: Int { workspaceSessions.count }
}
