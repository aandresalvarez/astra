import Foundation
import Testing
@testable import ASTRA

@Suite("What opens in the shelf")
struct WorkspaceShelfRulesTests {
    // MARK: Files

    @Test("An HTML file does not take the place of a page of the web")
    func htmlFile() {
        func target(_ path: String, _ address: String, canUseBrowser: Bool = true) -> WorkspaceShelfFileRule.Target {
            WorkspaceShelfFileRule.target(for: path, browserAddress: address, canUseBrowser: canUseBrowser)
        }
        #expect(target("/example/report.html", "") == .browser)
        #expect(target("/example/report.html", "about:blank") == .browser)
        #expect(target("/example/report.html", "file:///example/other.html") == .browser)
        #expect(target("/example/report.html", "https://example.org/form") == .document)
        #expect(target("/example/report.html", "http://localhost:3000") == .document)
        #expect(target("/example/report.html", "", canUseBrowser: false) == .document)
        #expect(target("/example/notes.md", "") == .document)
        #expect(target("/example/query.sql", "") == .document)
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

    @Test("The browser has the name of its page")
    func browserItem() {
        let shelf = shelf([.browser])
        #expect(WorkspaceShelfTabItem.items(of: shelf, documents: []).first?.title == "Browser")
        let item = WorkspaceShelfTabItem.items(
            of: shelf, documents: [], pageTitle: "Example Domain", pageAddress: "https://example.org"
        ).first
        #expect(item?.title == "Example Domain")
        #expect(item?.help == "https://example.org")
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
        #expect(closing(.document(c.id)).edited.isEmpty)
        #expect(closing(.files).edited.isEmpty)
        #expect(closing(.document(a.id)).question == "Save your changes to “a.md”?")
        #expect(closing(.document(a.id), others: true).edited.map(\.title) == ["b.md"])
        #expect(closing(.files, others: true).question == "Save your changes to 2 files?")
    }
}
