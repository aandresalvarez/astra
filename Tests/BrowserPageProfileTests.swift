import Foundation
import Testing
@testable import ASTRA

@Suite("Which pages share a sign-in")
@MainActor
struct BrowserPageProfileTests {
    private func url(_ text: String) throws -> URL { try #require(URL(string: text)) }
    private func site(_ text: String) throws -> String? { BrowserPageSite.name(of: try url(text)) }

    @Test("A host, its subdomains and its neighbours are one site")
    func oneSite() throws {
        #expect(try site("https://example.org/a") == "example.org")
        #expect(try site("https://mail.example.org") == site("https://docs.deep.example.org:8443/x"))
        #expect(try site("https://EXAMPLE.org./") == "example.org")
        #expect(try site("http://example.org") == site("https://example.org"))
        #expect(try site("https://one.example.co.uk") == site("https://two.example.co.uk"))
    }

    @Test("Two owners under one shared name are two sites")
    func sharedNames() throws {
        #expect(try site("https://example.org") != site("https://example.com"))
        #expect(try site("https://a.github.io") != site("https://b.github.io"))
        #expect(try site("https://a.co.uk") != site("https://b.co.uk"))
        #expect(try site("https://a.com.au") != site("https://b.com.au"))
        #expect(try site("https://www.a.vercel.app") == site("https://a.vercel.app"))
        #expect(try site("https://notexample.org") != site("https://example.org"))
    }

    @Test("Every port of this Mac is a site, and local files are one")
    func localSites() throws {
        #expect(try site("http://localhost:3000/a") == site("http://localhost:3000/b"))
        #expect(try site("http://localhost:3000") != site("http://localhost:4000"))
        #expect(try site("http://127.0.0.1:3000") != site("http://127.0.0.2:3000"))
        #expect(try site("http://192.0.2.10/") == "192.0.2.10:80")
        #expect(try site("file:///tmp/a.html") == site("file:///var/b.html"))
        #expect(try site("about:blank") == nil && site("data:text/plain,a") == nil)
    }

    @Test("A page of a site that the person knows gets the profile of that site, and another one a new profile")
    func sharing() throws {
        let profiles = BrowserPageProfiles()
        let first = profiles.profile(for: try url("https://mail.example.org"))
        profiles.visited(try url("https://mail.example.org"), with: first)
        #expect(profiles.profile(for: try url("https://docs.example.org")) === first)
        #expect(profiles.profile(for: try url("https://example.com")) !== first)
        #expect(profiles.profile(for: try url("about:blank")) !== first)
    }

    @Test("A profile with a second site is shared no more, and a host that only shows a sign-in is no site")
    func exactlyOneSite() throws {
        let profiles = BrowserPageProfiles()
        let address = try url("https://example.org")
        let profile = profiles.make()
        for text in ["https://accounts.google.com/v3/signin", "https://example.okta.com/app"] {
            let host = try url(text)
            profiles.visited(host, with: profile)
            #expect(profile.sites.isEmpty && profiles.profile(for: host) !== profile)
        }
        profiles.visited(address, with: profile)
        #expect(profiles.profile(for: address) === profile)
        profiles.visited(try url("https://example.com"), with: profile)
        #expect(profiles.profile(for: address) !== profile)
        #expect(profiles.profile(for: try url("https://example.com")) !== profile)
    }

    @Test("Of two profiles with one site, the last one that was used there counts")
    func mostRecent() throws {
        let profiles = BrowserPageProfiles()
        let address = try url("https://example.org")
        let first = profiles.make(), second = profiles.make()
        profiles.visited(address, with: first)
        profiles.visited(address, with: second)
        #expect(profiles.profile(for: address) === second)
        profiles.visited(address, with: first)
        #expect(profiles.profile(for: address) === first)
    }

    @Test("A profile that no page has any more is gone, with its sign-ins")
    func release() throws {
        let profiles = BrowserPageProfiles()
        let address = try url("https://example.org")
        weak var old: BrowserPageProfile?
        do {
            let profile = profiles.make()
            profiles.visited(address, with: profile)
            old = profile
            #expect(profiles.living.count == 1)
        }
        #expect(old == nil && profiles.living.isEmpty)
    }

    @Test("Each profile keeps its own cookies, and none on the disk")
    func stores() {
        let profiles = BrowserPageProfiles()
        let first = profiles.make(), second = profiles.make()
        #expect(first.websiteData !== second.websiteData)
        #expect(!first.websiteData.isPersistent && !second.websiteData.isPersistent)
    }
}
