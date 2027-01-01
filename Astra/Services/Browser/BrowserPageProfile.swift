import Foundation
import WebKit

/// The cookies and the sign-ins of the pages that share them.
///
/// Pages of one site share a sign-in, as in any browser. A page that the person
/// opens at another site does not: a task that has one page must not reach the
/// accounts that the person uses in the others. A page can open any address, so
/// with one set of cookies for all pages, one page would be every account.
///
/// Links are the exception. A page that follows a link to another site keeps its
/// profile, and so does the window that it opens, or a sign-in that goes over
/// several sites would never end.
@MainActor
final class BrowserPageProfile {
    let websiteData: WKWebsiteDataStore = .nonPersistent()

    /// The sites that the person visited with it. What a task opened does not
    /// count: the person would get this profile later for a tab of their own,
    /// sign in there, and the task would have the account.
    private(set) var sites: Set<String> = []

    private let pages = NSHashTable<ShelfBrowserPageLife>.weakObjects()

    /// Whether a page that is still open has it too.
    func isShared(besides page: ShelfBrowserPageLife) -> Bool { pages.allObjects.contains { $0 !== page } }

    func joined(by page: ShelfBrowserPageLife) { pages.add(page) }
    func left(by page: ShelfBrowserPageLife) { pages.remove(page) }

    fileprivate func add(_ site: String) { sites.insert(site) }
}

/// Which profile a page gets. One for each workspace.
@MainActor
final class BrowserPageProfiles {
    /// Weak: the pages own their profile, and the last one that closes takes
    /// the sign-ins with it. The most recent one is last.
    private struct Known { weak var profile: BrowserPageProfile? }
    private var known: [Known] = []

    /// The profile for a page that the person opens at this address. One with
    /// which they visited this site and no other: a second site could have a
    /// sign-in of its own, and the new page would bring it to whoever gets it.
    func profile(for address: URL) -> BrowserPageProfile {
        guard let site = BrowserPageSite.name(of: address) else { return make() }
        return living.last { $0.sites == [site] } ?? make()
    }

    /// Shared with no other page. Also for an empty page in which a task opens
    /// the first address: it must not start with a sign-in of another page.
    func make() -> BrowserPageProfile {
        let profile = BrowserPageProfile()
        keep(profile)
        return profile
    }

    /// The person is at this address, with this profile.
    func visited(_ address: URL, with profile: BrowserPageProfile) {
        guard let site = Self.siteOfVisit(at: address) else { return }
        profile.add(site)
        keep(profile)
    }

    /// A host that only shows a sign-in is on the way to a site, and leads to
    /// many of them, so nobody visits it.
    static func siteOfVisit(at address: URL) -> String? {
        PageSignIn.isSignInHost(address.absoluteString) ? nil : BrowserPageSite.name(of: address)
    }

    /// Those that a page still has.
    var living: [BrowserPageProfile] { known.compactMap(\.profile) }

    private func keep(_ profile: BrowserPageProfile) {
        known.removeAll { $0.profile == nil || $0.profile === profile }
        known.append(Known(profile: profile))
    }
}

/// What counts as one site.
enum BrowserPageSite {
    /// The same name for a host, its subdomains and its neighbours under one
    /// owner. Nil for a page that belongs to no site, such as `about:blank`.
    static func name(of address: URL) -> String? {
        if address.isFileURL { return "file" }
        guard let scheme = address.scheme?.lowercased(), ["http", "https"].contains(scheme),
              var host = address.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
        while host.hasSuffix(".") { host.removeLast() }
        if isLocal(host) || isNumeric(host) {
            // Every project that runs on this Mac has the same host.
            return "\(host):\(address.port ?? (scheme == "https" ? 443 : 80))"
        }
        let labels = host.split(separator: ".")
        let length = sharedSuffixLength(labels) + 1
        return labels.suffix(length).joined(separator: ".")
    }

    /// This Mac: `localhost` and its names, and the addresses that lead here.
    static func isLocal(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host == "0.0.0.0"
            || (host.hasPrefix("127.") && isNumeric(host))
    }

    private static func isNumeric(_ host: String) -> Bool {
        host.contains(":") || host.split(separator: ".").allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    /// How many labels at the end belong to no single owner: one for `org`, two
    /// for `co.uk` or `github.io`.
    private static func sharedSuffixLength(_ labels: [Substring]) -> Int {
        guard labels.count > 1 else { return 0 }
        let last = labels[labels.count - 1], second = labels[labels.count - 2]
        if hosting.contains("\(second).\(last)") { return 2 }
        // `co.uk`, `com.au`, `ac.jp`: a country and one of the usual groups.
        return last.count == 2 && countryGroups.contains(String(second)) ? 2 : 1
    }

    private static let countryGroups: Set<String> = [
        "ac", "co", "com", "edu", "go", "gob", "gov", "gouv", "gv", "id", "mil", "ne", "net", "nhs", "nom", "or", "org", "sch"
    ]

    /// Services where every customer has a name of their own under one domain.
    /// A short list is enough: a name that is missing here joins two sites of
    /// one service, it never opens a page to all the others.
    private static let hosting: Set<String> = [
        "appspot.com", "azurewebsites.net", "blogspot.com", "cloudfront.net", "firebaseapp.com", "fly.dev",
        "github.io", "gitlab.io", "glitch.me", "herokuapp.com", "myshopify.com", "netlify.app", "ngrok.io",
        "onrender.com", "pages.dev", "readthedocs.io", "surge.sh", "vercel.app", "web.app", "wordpress.com", "workers.dev"
    ]
}
