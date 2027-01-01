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
        ("http://localhost:3000", "http://localhost:3000"),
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

    @Test("The person edits the whole address")
    func editing() {
        var edit = ShelfBrowserAddressEditModel(), text = ""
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
        var edit = ShelfBrowserAddressEditModel(), text = ""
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
        var edit = ShelfBrowserAddressEditModel(), text = ""
        edit.focusGained(text: &text, currentURL: "")
        text = "exam"
        edit.reverted(text: &text, currentURL: "")
        #expect(text.isEmpty)
        edit.focusLost(text: &text, currentURL: "")
        #expect(!edit.hasPendingEdit)
    }

    @Test("Return at rest loads the page itself, and not what the field shows of it")
    func submit() {
        var edit = ShelfBrowserAddressEditModel(), text = ""
        edit.navigationCommitted(text: &text, currentURL: "file:///example/report.html")
        #expect(text == "report.html")
        #expect(edit.submissionTarget(
            text: text, currentURL: "file:///example/report.html", isFocused: false, hasDisplayablePage: true
        ) == "file:///example/report.html")
    }

    @Test("What the person typed survives the click that takes the focus away")
    func editSurvivesBlur() {
        var edit = ShelfBrowserAddressEditModel(), text = ""
        edit.navigationCommitted(text: &text, currentURL: address)
        // Also when it is what the field shows of the page at rest.
        for typed in ["example.com/other", "example.org/pull/7"] {
            edit.focusGained(text: &text, currentURL: address)
            text = typed
            edit.focusLost(text: &text, currentURL: address)
            #expect(text == typed && edit.hasPendingEdit)
            #expect(edit.submissionTarget(text: text, currentURL: address, isFocused: false, hasDisplayablePage: true) == typed)
        }
    }

    @Test("A pending edit survives a focus that changes nothing")
    func pendingEditSurvivesRefocus() {
        var edit = ShelfBrowserAddressEditModel(), text = ""
        edit.navigationCommitted(text: &text, currentURL: address)
        edit.focusGained(text: &text, currentURL: address)
        text = "example.com/other"
        edit.focusLost(text: &text, currentURL: address)
        edit.focusGained(text: &text, currentURL: address)
        #expect(text == "example.com/other")
        edit.focusLost(text: &text, currentURL: address)
        #expect(text == "example.com/other")
        #expect(edit.submissionTarget(
            text: text, currentURL: address, isFocused: false, hasDisplayablePage: true
        ) == "example.com/other")
    }

    @Test("Typing the whole address of the page ends a pending edit")
    func restoredByHand() {
        var edit = ShelfBrowserAddressEditModel(), text = ""
        edit.navigationCommitted(text: &text, currentURL: address)
        edit.focusGained(text: &text, currentURL: address)
        text = "example.com/other"
        edit.focusLost(text: &text, currentURL: address)
        edit.focusGained(text: &text, currentURL: address)
        text = address
        edit.focusLost(text: &text, currentURL: address)
        #expect(!edit.hasPendingEdit)
        #expect(text == "example.org/pull/7")
    }

    @Test("Another page ends a pending edit and has its own address in the field")
    func navigationEndsPendingEdit() {
        var edit = ShelfBrowserAddressEditModel(), text = ""
        edit.navigationCommitted(text: &text, currentURL: address)
        edit.focusGained(text: &text, currentURL: address)
        text = "example.com/other"
        edit.focusLost(text: &text, currentURL: address)
        edit.navigationCommitted(text: &text, currentURL: "https://example.com/other")
        #expect(!edit.hasPendingEdit)
        #expect(text == "example.com/other")
    }
}
