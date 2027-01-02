import Foundation
import Testing
@testable import ASTRA

@Suite("What opens in the shelf")
struct WorkspaceShelfRulesTests {
    // MARK: Files

    @Test("An HTML file opens as a page, and as text where the browser is off")
    func htmlFile() {
        #expect(WorkspaceShelfFileRule.target(for: "/example/report.html", canUseBrowser: true) == .browser)
        #expect(WorkspaceShelfFileRule.target(for: "/example/report.html", canUseBrowser: false) == .document)
        for path in ["/example/notes.md", "/example/query.sql"] {
            #expect(WorkspaceShelfFileRule.target(for: path, canUseBrowser: true) == .document)
        }
    }

    @Test("The tiles of New tab have the names and the signs of their tabs")
    func tiles() {
        #expect(WorkspaceCanvasItem.markdown.tileTitle == "Files")
        #expect(WorkspaceCanvasItem.browser.tileTitle == "Browser")
        #expect(WorkspaceCanvasItem.browser.tileSymbolName == WorkspaceShelfTab.pageSymbolName)
        #expect(WorkspaceCanvasItem.plan.tileSymbolName == WorkspaceShelfTab.plan.symbolName)
        #expect(WorkspaceShelfStartOffers(items: [.markdown, .browser]).canUseBrowser)
        #expect(!WorkspaceShelfStartOffers(items: [.markdown]).canUseBrowser)
    }

    // MARK: Addresses

    @Test("An address opens in the browser", arguments: [
        ("https://example.org/a?b=c", "https://example.org/a?b=c"),
        ("  example.org ", "example.org"),
        ("www.example.org", "www.example.org"),
        ("example.org/notes.md", "example.org/notes.md"),
        ("localhost:3000/app", "http://localhost:3000/app"),
        ("127.0.0.1", "http://127.0.0.1"),
        ("build-server:8080", "http://build-server:8080")
    ])
    func certainAddress(text: String, address: String) {
        #expect(WorkspaceShelfAddress(text) == .certain(address))
    }

    @Test("A name that can be a file too finds files first", arguments: ["notes.md", "readme.txt", "figure.png", "data.zip"])
    func possibleAddress(text: String) {
        #expect(WorkspaceShelfAddress(text) == .possible(text))
    }

    @Test("Other text only finds files", arguments: [
        "", "report", "final report.org", "/example/notes.md", "~/notes", ".gitignore", "https://", "ftp://example.org",
        "v1.2", "1.2.3.4.5", "a:b:c", "report:draft", "example..org", "-example.org"
    ])
    func noAddress(text: String) {
        #expect(WorkspaceShelfAddress(text) == .none)
    }

    // MARK: The web

    @Test("Words that are no address and no file can be looked for on the web", arguments: [
        ("  annual report ", "annual report"), ("report", "report"), ("swift 6.1 actors", "swift 6.1 actors"),
        ("v1.2", "v1.2"), ("what is https://", "what is https://")
    ])
    func webSearch(text: String, words: String) {
        #expect(WorkspaceShelfAddress.webSearch(for: text) == words)
    }

    @Test("An address, a path and the name of a file are not", arguments: [
        "", "example.org", "localhost:3000", "notes.md", "data_v2.csv", ".gitignore", "/example/my notes.md", "~/notes",
        "https://", "ftp://example.org"
    ])
    func noWebSearch(text: String) {
        #expect(WorkspaceShelfAddress.webSearch(for: text) == nil)
    }

    @Test("Words with a dot are looked for too, and not read as an address")
    func searchAddress() throws {
        let url = try #require(ShelfBrowserAddress.searchURL(for: "swift 6.1 actors"))
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        #expect(query == [URLQueryItem(name: "q", value: "swift 6.1 actors")])
        // An open page takes it as it is.
        #expect(ShelfBrowserAddress.normalizedURL(from: url.absoluteString) == url)
        #expect(ShelfBrowserAddress.normalizedURL(from: "annual report") == ShelfBrowserAddress.searchURL(for: "annual report"))
    }

    @Test("Return opens the first file, and searches the web only without one")
    func startPick() {
        let file = URL(fileURLWithPath: "/example/report.md")
        func pick(
            _ text: String, file: URL? = nil, isSearching: Bool = false, canUseBrowser: Bool = true
        ) -> WorkspaceShelfStartPick? {
            WorkspaceShelfStartPick(text, firstFile: file, isSearching: isSearching, canUseBrowser: canUseBrowser)
        }
        #expect(pick("report", file: file) == .openFile(file))
        #expect(pick("report", file: file, isSearching: true) == .openFile(file))
        #expect(pick("report", isSearching: true) == nil)
        #expect(pick("report") == .searchWeb("report"))
        #expect(pick("report", canUseBrowser: false) == nil)
        #expect(pick("example.org", file: file) == .openAddress("example.org"))
        #expect(pick("notes.md", file: file) == .openFile(file))
        #expect(pick("notes.md") == .openAddress("notes.md"))
        #expect(pick("notes.md", canUseBrowser: false) == nil)
    }

    // MARK: Kinds that the workspace turned off

    @Test("A kind that waits for a task is not off")
    func off() {
        let policy = ShelfAvailabilityPolicy(disabledShelfIDs: [.browser])
        #expect(policy.isOff(.browser))
        for item in [WorkspaceCanvasItem.plan, .markdown, .query, .appPreview] { #expect(!policy.isOff(item)) }
    }

    @Test("Plan and Query say in one line what is missing")
    func notices() {
        #expect(WorkspaceShelfNotice.text(for: .plan, hasTask: false, hasContent: false) == "Open a task to see its plan.")
        #expect(WorkspaceShelfNotice.text(for: .query, hasTask: true, hasContent: false) == "This task has no query.")
        // Kept from the task before.
        #expect(WorkspaceShelfNotice.text(for: .query, hasTask: false, hasContent: true) != nil)
        #expect(WorkspaceShelfNotice.text(for: .plan, hasTask: true, hasContent: true) == nil)
        #expect(WorkspaceShelfNotice.text(for: .files, hasTask: false, hasContent: false) == nil)
    }

    // MARK: The strip

    private func document(_ path: String, text: String = "saved", saved: String = "saved") -> ShelfMarkdownDocument {
        let url = URL(fileURLWithPath: path)
        return ShelfMarkdownDocument(
            id: url.path, fileURL: url, title: url.lastPathComponent, kind: .infer(from: url), content: text,
            savedContent: saved, fileByteSize: 0, modifiedAt: nil, isLargePreview: false, contentSignature: ""
        )
    }

    private func shelf(_ tabs: [WorkspaceShelfTab]) -> WorkspaceShelfTabs {
        var shelf = WorkspaceShelfTabs()
        tabs.forEach { shelf.open($0) }
        return shelf
    }

    @Test("Two files with one name say their folders, and an edited one is marked")
    func items() {
        let shelf = shelf([.document("/example/a/notes.md"), .document("/example/b/notes.md"), .document("/example/plan.json")])
        let items = WorkspaceShelfTabItem.items(of: shelf, documents: [
            document("/example/a/notes.md"), document("/example/b/notes.md", text: "changed"), document("/example/plan.json")
        ])
        #expect(items.map(\.title) == ["notes.md (a)", "notes.md (b)", "plan.json"])
        #expect(items.map(\.isEdited) == [false, true, false])
        #expect(items[2].symbolName == ShelfTextDocumentKind.json.systemImage)
        #expect(items[0].help == "/example/a/notes.md")
    }

    @Test("Each page has a name of its own, and its address as the help text")
    func pageItems() {
        let titled = UUID(), untitled = UUID(), empty = UUID()
        let names: [UUID: WorkspacePageNames.Name] = [
            titled: .init(title: "Example Domain", address: "https://example.org/a"),
            untitled: .init(title: " ", address: "https://example.org/b")
        ]
        let items = WorkspaceShelfTabItem.items(
            of: shelf([.page(titled), .page(untitled), .page(empty)]), documents: [],
            pageName: { names[$0] ?? .init() }
        )
        #expect(items.map(\.title) == ["Example Domain", "example.org", "New page"])
        #expect(items.map(\.help) == ["https://example.org/a", "https://example.org/b", "New page"])
        #expect(items.map(\.isEmptyPage) == [false, false, true])
        #expect(items.allSatisfy { $0.symbolName == "globe" && $0.accessibilityValue.isEmpty })
    }

    @Test("The tab of a page says what a task does with it")
    func pageUses() {
        func value(_ state: TaskPageState, isOwn: Bool) -> String {
            WorkspaceShelfTabItem(
                tab: .page(UUID()), title: "", symbolName: "", help: "", use: .init(state: state, isOwn: isOwn)
            ).accessibilityValue
        }
        #expect(value(.idle, isOwn: true) == "This task can use it")
        #expect(value(.working, isOwn: true) == "This task is using it")
        #expect(value(.paused, isOwn: true) == "You have control")
        #expect(value(.signIn, isOwn: true) == "It needs you to sign in")
        #expect(value(.idle, isOwn: false) == "Another task can use it")
        #expect(value(.working, isOwn: false) == "Another task is using it")
        // Each state of each kind can be told apart.
        let states: [TaskPageState] = [.idle, .working, .paused, .signIn]
        #expect(Set(states.flatMap { [value($0, isOwn: true), value($0, isOwn: false)] }).count == 8)
    }

    @Test("Tabs get narrow together, and stop at a width that can be read")
    func tabWidths() {
        #expect(WorkspaceShelfStripLayout.tabWidth(count: 1, available: 400) == 176)
        #expect(WorkspaceShelfStripLayout.tabWidth(count: 4, available: 400) == 100)
        #expect(WorkspaceShelfStripLayout.tabWidth(count: 9, available: 400) == 92)
        #expect(WorkspaceShelfStripLayout.tabWidth(count: 0, available: 0) == 92)
    }

    // MARK: Text that is not saved

    @Test("The question counts only the edited files that close")
    func closing() {
        let a = document("/example/a.md", text: "changed")
        let b = document("/example/b.md", text: "changed")
        let c = document("/example/c.md")
        let shelf = shelf([.files, .document(a.id), .document(b.id), .document(c.id)])
        func closing(_ tab: WorkspaceShelfTab, others: Bool = false) -> WorkspaceShelfClosing {
            WorkspaceShelfClosing(tab, closesOthers: others, in: shelf, documents: [a, b, c])
        }
        #expect(closing(.document(c.id)).question == nil)
        #expect(closing(.files).question == nil)
        #expect(closing(.document(a.id)).question == .unsaved)
        #expect(closing(.document(a.id)).unsavedTitle == "Save your changes to “a.md”?")
        #expect(closing(.document(a.id), others: true).edited.map(\.title) == ["b.md"])
        #expect(closing(.files, others: true).unsavedTitle == "Save your changes to 2 files?")
    }

    // MARK: Pages that a task is using

    @Test("Only a page that a task is using asks before it closes")
    func closingPages() {
        let used = UUID(), other = UUID()
        let edited = document("/example/a.md", text: "changed")
        let shelf = shelf([.page(used), .files, .page(other), .document(edited.id)])
        func closing(_ tab: WorkspaceShelfTab, others: Bool = false) -> WorkspaceShelfClosing {
            WorkspaceShelfClosing(tab, closesOthers: others, in: shelf, documents: [edited], pagesInUse: [used])
        }
        #expect(closing(.page(used)).question == .pageInUse(used))
        #expect(closing(.page(used)).tabs == [.page(used)])
        #expect(closing(.page(other)).question == nil)

        // The page in use stays, so only the text is a question.
        let others = closing(.files, others: true)
        #expect(others.tabs == [.page(other), .document(edited.id)])
        #expect(others.question == .unsaved)

        // The tab that stays asks nothing about itself.
        let kept = closing(.page(used), others: true)
        #expect(kept.tabs == [.files, .page(other), .document(edited.id)])
        #expect(kept.question == .unsaved)
    }

    @Test("Close other tabs has something to close only beside a page in use")
    func closesWithOthers() {
        func item(_ state: TaskPageState?) -> WorkspaceShelfTabItem {
            WorkspaceShelfTabItem(
                tab: .page(UUID()), title: "", symbolName: "", help: "", use: state.map { .init(state: $0, isOwn: true) }
            )
        }
        #expect(item(nil).closesWithOthers)
        #expect(item(.idle).closesWithOthers)
        for state in [TaskPageState.working, .paused, .signIn] { #expect(!item(state).closesWithOthers) }
    }

    @Test("The question stands under its tab and inside the shelf")
    func closingSpot() {
        func x(_ tabX: CGFloat, shelf: CGFloat) -> CGFloat {
            WorkspaceShelfClosingSpot.origin(
                under: CGRect(x: tabX, y: 0, width: 120, height: 50), shelfWidth: shelf
            ).x
        }
        #expect(x(60, shelf: 500) == 60)
        #expect(x(300, shelf: 500) == 172)
        #expect(x(-40, shelf: 500) == 8)
        // Never outside at the left, where the page beside the shelf is.
        #expect(x(100, shelf: 300) == 8)
    }
}
