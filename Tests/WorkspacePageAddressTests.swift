import Foundation
import Testing
@testable import ASTRA

@Suite("The address of a page in the shelf")
struct WorkspacePageAddressTests {
    @Test("The address loses only what every page has", arguments: [
        ("https://example.org/pull/7", "example.org/pull/7"),
        ("https://example.org/", "example.org"),
        ("https://www.example.org", "www.example.org"),
        ("https://example.org/?q=a", "example.org/?q=a"),
        ("https://example.org/#top/", "example.org/#top/"),
        // Not secure, so it stays to be seen.
        ("http://example.org/a", "http://example.org/a"),
        ("file:///example/my%20report.html", "my report.html"),
        ("about:blank", ""),
        ("", "")
    ])
    func atRest(address: String, text: String) {
        #expect(WorkspacePageAddress.text(for: address) == text)
    }

    @Test("The same page has one tab, also when its address is written in another way")
    func same() throws {
        func isSame(_ address: String, _ target: String) throws -> Bool {
            WorkspacePageAddress.isSame(address, try #require(URL(string: target)))
        }
        #expect(try isSame("https://example.org/", "https://EXAMPLE.org"))
        #expect(try isSame("file:///example/a.html", "file:///example/b/../a.html"))
        #expect(try !isSame("https://example.org/a", "https://example.org/A"))
        #expect(try !isSame("https://example.org/a", "http://example.org/a"))
        #expect(try !isSame("https://example.org/a?b=1", "https://example.org/a"))
        #expect(try !isSame("https://example.org/example/a.html", "file:///example/a.html"))
        #expect(try !isSame("", "https://example.org"))
        #expect(try !isSame("about:blank", "https://example.org"))
    }

    // MARK: The field

    private let address = "https://example.org/pull/7"

    private func makeEdit() -> ShelfBrowserAddressEditModel {
        ShelfBrowserAddressEditModel(display: WorkspacePageAddress.text(for:))
    }

    @Test("The person edits the whole address")
    func editing() {
        var edit = makeEdit(), text = ""
        edit.navigationCommitted(text: &text, currentURL: address)
        #expect(text == "example.org/pull/7")
        edit.focusGained(text: &text, currentURL: address)
        #expect(text == address)
        edit.focusLost(text: &text, currentURL: address)
        #expect(text == "example.org/pull/7")
        #expect(!edit.hasPendingEdit)
    }

    @Test("Esc puts the address of the page back")
    func revert() {
        var edit = makeEdit(), text = ""
        edit.navigationCommitted(text: &text, currentURL: address)
        edit.focusGained(text: &text, currentURL: address)
        text = "example.org/other"
        edit.reverted(text: &text, currentURL: address)
        #expect(text == address)
        edit.focusLost(text: &text, currentURL: address)
        #expect(text == "example.org/pull/7")
        #expect(!edit.hasPendingEdit)
    }

    @Test("Esc empties the field of an empty page")
    func revertEmpty() {
        var edit = makeEdit(), text = ""
        edit.focusGained(text: &text, currentURL: "")
        text = "exam"
        edit.reverted(text: &text, currentURL: "")
        #expect(text.isEmpty)
        edit.focusLost(text: &text, currentURL: "")
        #expect(!edit.hasPendingEdit)
    }

    @Test("Return at rest loads the page itself, and not what the field shows of it")
    func submit() {
        var edit = makeEdit(), text = ""
        edit.navigationCommitted(text: &text, currentURL: "file:///example/report.html")
        #expect(text == "report.html")
        #expect(edit.submissionTarget(
            text: text, currentURL: "file:///example/report.html", isFocused: false, hasDisplayablePage: true
        ) == "file:///example/report.html")
    }
}
