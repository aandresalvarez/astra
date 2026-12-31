import Foundation
import WebKit

/// What one request of an agent may still do in a page. It follows the request
/// into everything that it starts.
struct ShelfBrowserPageLease: Sendable {
    /// The page was given to the task at this moment.
    let generation: UUID
    /// What the request showed. Stop, and the end of the run, refuse them.
    let tokens: [String]
    /// How often the person had taken the page over when the request began.
    var takeovers = 0

    @TaskLocal static var current: ShelfBrowserPageLease?

    struct Gone: LocalizedError {
        var errorDescription: String? { TaskPageAnswers.pageGoneMessage }
    }

    struct TakenOver: LocalizedError {
        var errorDescription: String? { TaskPageAnswers.partIsDone }
    }
}

/// What a session keeps only when it is a page in the shelf.
@MainActor
final class ShelfBrowserPageLife {
    /// Chosen when the page loads its first address, because the web view is
    /// made then and keeps its cookies. Another one needs another web view.
    var profile: BrowserPageProfile? {
        didSet {
            guard profile !== oldValue else { return }
            oldValue?.left(by: self)
            profile?.joined(by: self)
            sites = []
        }
    }
    /// The sites that the person visited in this page with that profile.
    private var sites: Set<String> = []
    var isOpenedByPage = false
    /// What WebKit made for a window that another page opens.
    var windowConfiguration: WKWebViewConfiguration?

    /// The page loads its old address again. Until it is there, the address and
    /// the title of before are still true.
    var isWaking = false

    /// The person asked for the next load, whatever the task does now.
    var personLoads = false
    /// The task made the last load, so its site is not one that the person
    /// visited.
    var taskLoads = false
    var isLoadOpen = false
    /// The last command that could change the page ended.
    var agentLeft: Date?

    /// The last request of the task that had the page has ended.
    var whenAtRest: (() -> Void)?
    /// Nothing runs in the page any more, no command of the person either.
    var whenFree: (() -> Void)?

    /// Test seam: the address and the fields, without a page in WebKit.
    var signInLookForTesting: (() -> PageSignIn.Look)?

    /// The person goes to a site where they were not in this page, with a
    /// profile that another page has too. A sign-in there would be one of that
    /// page as well, and a task can have it. An address of no site, such as
    /// `about:blank`, asks for no sign-in.
    func hasToLeaveProfile(for address: URL) -> Bool {
        guard let profile, let site = BrowserPageSite.name(of: address) else { return false }
        return !sites.contains(site) && profile.isShared(besides: self)
    }

    /// The person is at this address.
    func visited(_ address: URL, in profiles: BrowserPageProfiles?) {
        guard let profile else { return }
        profiles?.visited(address, with: profile)
        if let site = BrowserPageProfiles.siteOfVisit(at: address) { sites.insert(site) }
    }
}
