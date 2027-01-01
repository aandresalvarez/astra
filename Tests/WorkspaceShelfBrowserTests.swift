import Foundation
import SwiftData
import Testing
@testable import ASTRA

/// `ShelfBrowserSessionStore` with a workspace: without an open task each one has
/// a page of its own. The window asks it for no browser with workspace
/// navigation; `WorkspacePageStore` has the pages there.
@Suite("The browser of a workspace", .serialized)
@MainActor
struct WorkspaceShelfBrowserTests {
    @MainActor
    private final class Pages {
        var sessions: Set<ObjectIdentifier> = []
        var made = 0
    }

    private let pages = Pages()
    private let registry = ShelfBrowserBridgeRegistry()
    private let reports = ShelfFilesOwner(id: UUID(), ownerID: nil)
    private let site = ShelfFilesOwner(id: UUID(), ownerID: nil)

    private func store(capacity: Int = 6) -> ShelfBrowserSessionStore {
        ShelfBrowserSessionStore(
            maxLiveTaskSessions: capacity,
            sessionFactory: { [pages, registry] in
                pages.made += 1
                return ShelfBrowserSession(registry: registry)
            },
            evictionEligibility: { _ in true },
            hasPage: { [pages] in pages.sessions.contains(ObjectIdentifier($0)) }
        )
    }

    private func session(
        _ store: ShelfBrowserSessionStore, _ workspace: ShelfFilesOwner?, task: UUID? = nil, pinned: Bool = true
    ) -> ShelfBrowserSession {
        store.session(for: task, pinnedToTask: pinned, enabledBrowserAdapters: [], workspace: workspace)
    }

    @Test("A page stays with its workspace")
    func ownPage() {
        let store = store()
        let first = session(store, reports)
        pages.sessions.insert(ObjectIdentifier(first))
        let second = session(store, site)
        defer { [first, second].forEach { $0.teardown() } }
        #expect(second !== first)
        pages.sessions.insert(ObjectIdentifier(second))
        #expect(session(store, reports) === first)
        #expect(session(store, site) === second)
        #expect(pages.made == 2)
    }

    @Test("A browser without a page goes to the next workspace")
    func emptyBrowser() {
        let store = store()
        let first = session(store, reports)
        defer { first.teardown() }
        #expect(session(store, site) === first)
        #expect(pages.made == 1)
    }

    @Test("Without workspace navigation, and with one browser for all tasks, there is one page")
    func onePage() {
        for (workspaces, pinned) in [([nil, nil], true), ([reports, site], false)] as [([ShelfFilesOwner?], Bool)] {
            let store = store()
            let first = session(store, workspaces[0], pinned: pinned)
            defer { first.teardown() }
            pages.sessions.insert(ObjectIdentifier(first))
            #expect(session(store, workspaces[1], pinned: pinned) === first)
        }
    }

    @Test("A new task takes the page of its workspace, and never the page of another one")
    func promotion() {
        let store = store()
        let draft = session(store, reports)
        pages.sessions.insert(ObjectIdentifier(draft))
        let task = UUID()
        func promote(from workspace: ShelfFilesOwner) -> Bool {
            store.promoteSharedSession(to: task, pinnedToTask: true, isPresented: false, workspace: workspace)
        }
        #expect(!promote(from: site))
        #expect(promote(from: reports))
        let next = session(store, reports)
        defer { [draft, next].forEach { $0.teardown() } }
        #expect(next !== draft)
        #expect(session(store, reports, task: task) === draft)
    }

    @Test("A deleted workspace gives its page back")
    func release() {
        let store = store()
        let first = session(store, reports)
        pages.sessions.insert(ObjectIdentifier(first))
        let second = session(store, site)
        pages.sessions.insert(ObjectIdentifier(second))
        store.releaseSession(of: reports)
        #expect(session(store, site) === second)
        store.releaseSession(of: site)
        let third = session(store, site)
        defer { [first, second, third].forEach { $0.teardown() } }
        #expect(third !== second)
        #expect(session(store, reports) === third)
    }

    @Test("Pages that wait have a limit, and the oldest one goes first")
    func limit() {
        let store = store(capacity: 1)
        let workspaces = [reports, site, ShelfFilesOwner(id: UUID(), ownerID: nil)]
        let opened = workspaces.map { workspace in
            let session = session(store, workspace)
            pages.sessions.insert(ObjectIdentifier(session))
            return session
        }
        defer { opened.forEach { $0.teardown() } }
        #expect(session(store, site) === opened[1])
        let again = session(store, reports)
        defer { again.teardown() }
        #expect(again !== opened[0])
    }
}
