import Foundation
import Testing
@testable import ASTRA

@MainActor
@Suite("Memory lifecycle")
struct MemoryLifecycleTests {
    @Test("right-panel presentation model releases with its owner")
    func rightPanelPresentationModelReleases() throws {
        let suiteName = "memory-lifecycle.right-panel.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        weak var releasedModel: RightPanelPresentationModel?

        do {
            let model = RightPanelPresentationModel(defaults: defaults)
            model.openShelfTab(.files, in: .ephemeral(UUID()))
            releasedModel = model
        }

        #expect(releasedModel == nil)
    }

    @Test("releasing the document session of a workspace drops store ownership")
    func markdownSessionReleases() {
        let store = ShelfMarkdownSessionStore()
        let workspaceID = UUID()
        weak var releasedSession: ShelfMarkdownSession?

        do {
            releasedSession = store.session(forWorkspaceID: workspaceID)
        }
        store.releaseSession(forWorkspaceID: workspaceID)

        #expect(store.workspaceSessionCountForTesting == 0)
        #expect(releasedSession == nil)
    }

    @Test("The list of open document sessions keeps none of them in memory")
    func markdownRegistryKeepsNothing() {
        // The table reads some of its older members while it adds one, so a
        // single pair of sessions does not show this every time.
        var kept = 0
        for _ in 0..<500 {
            weak var older: ShelfMarkdownSession?
            do {
                let first = ShelfMarkdownSession(), second = ShelfMarkdownSession()
                older = first
                withExtendedLifetime(second) {}
            }
            if older != nil { kept += 1 }
        }
        #expect(kept == 0)
    }
}
