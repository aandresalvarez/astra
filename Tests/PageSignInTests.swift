import Foundation
import Testing
@testable import ASTRA

@Suite("When a page asks the person to sign in")
struct PageSignInTests {
    private let page = "https://example.org/start"
    private func field(_ type: String, _ autocomplete: String = "", visible: Bool = true, enabled: Bool = true) -> PageSignIn.Field {
        PageSignIn.Field(type: type, autocomplete: autocomplete, isVisible: visible, isEnabled: enabled)
    }

    @Test("A password or a code that the person can type in")
    func secrets() {
        #expect(PageSignIn.isNeeded(at: page, fields: [field("text"), field("password")]))
        #expect(PageSignIn.isNeeded(at: page, fields: [field("Password", "current-password")]))
        #expect(PageSignIn.isNeeded(at: page, fields: [field("text", "section-a One-Time-Code")]))
        #expect(PageSignIn.isNeeded(at: page, fields: [field("password", "new-password"), field("password")]))
    }

    @Test("Not a field that nobody can use, a new password, or a page without one")
    func noSecrets() {
        #expect(!PageSignIn.isNeeded(at: page, fields: []))
        #expect(!PageSignIn.isNeeded(at: page, fields: [field("text"), field("email", "username")]))
        #expect(!PageSignIn.isNeeded(at: page, fields: [field("password", visible: false), field("password", enabled: false)]))
        #expect(!PageSignIn.isNeeded(at: page, fields: [field("password", "new-password")]))
    }

    @Test("A known sign-in host asks before it has a field", arguments: [
        "https://accounts.google.com/v3/signin", "https://login.microsoftonline.com/common/oauth2", "https://example.okta.com/app"
    ])
    func hosts(address: String) {
        #expect(PageSignIn.isNeeded(at: address, fields: []))
    }

    @Test("Only a field for a secret says that the page cannot pass by itself")
    func secretOfALook() {
        func asks(_ fields: [PageSignIn.Field]) -> Bool {
            PageSignIn.Look(address: "https://accounts.google.com/one", fields: fields).asksForASecret
        }
        #expect(asks([field("text"), field("password")]) && asks([field("text", "one-time-code")]))
        #expect(!asks([]) && !asks([field("email")]) && !asks([field("password", visible: false)]))
        #expect(!asks([field("password", "new-password")]))
    }

    @Test("A host that only looks like one does not", arguments: [
        "https://okta.com/", "https://www.okta.com/", "https://developer.okta.com/docs", "https://notokta.com/",
        "https://accounts.google.com.example.org/", "https://example.org/accounts.google.com"
    ])
    func otherHosts(address: String) {
        #expect(!PageSignIn.isNeeded(at: address, fields: []))
    }

    @Test("Never a page of this Mac, or one that is no web page", arguments: [
        "http://localhost:3000/login", "http://app.localhost/login", "http://127.0.0.1:8080/", "http://[::1]:8080/",
        "file:///tmp/login.html", "about:blank", ""
    ])
    func localPages(address: String) {
        #expect(!PageSignIn.isPossible(at: address))
        #expect(!PageSignIn.isNeeded(at: address, fields: [field("password")]))
    }

    @Test("The place of a page has no query, and a sign-in host is one place")
    func places() {
        #expect(PageSignIn.place(of: "https://example.org/a?b=1#c") == "https://example.org/a")
        #expect(PageSignIn.place(of: "https://example.org/a") != PageSignIn.place(of: "https://example.org/b"))
        #expect(PageSignIn.place(of: "https://accounts.google.com/one?x=1") == PageSignIn.place(of: "https://accounts.google.com/two"))
    }

    @Test("The answer of the page is read, and nonsense is no answer")
    func parsing() throws {
        let look = try #require(PageSignIn.look(fromJSON: #"{"address":"https://example.org/","fields":[{"type":"password","autocomplete":"","isVisible":true,"isEnabled":true}]}"#))
        #expect(look == PageSignIn.Look(address: "https://example.org/", fields: [field("password")]))
        #expect(PageSignIn.look(fromJSON: "") == nil)
    }
}
