import Foundation

/// Whether a page asks the person to sign in.
///
/// A task never types a password or a code, so it stops there and the person
/// does it. A page that only has a "Sign in" link does not stop the task.
enum PageSignIn {
    /// What matters of one field of a page.
    struct Field: Equatable, Decodable {
        var type: String
        var autocomplete = ""
        var isVisible = true
        var isEnabled = true

        /// A field for a new password belongs to a form that makes an account.
        fileprivate var asksForASecret: Bool {
            guard isVisible, isEnabled else { return false }
            let purposes = autocomplete.lowercased().split(separator: " ")
            if purposes.contains("one-time-code") { return true }
            return type.lowercased() == "password" && !purposes.contains("new-password")
        }
    }

    /// The fields, and the address of the document that has them.
    struct Look: Equatable, Decodable {
        var address: String
        var fields: [Field]

        /// Such a page never goes on without the person.
        var asksForASecret: Bool { fields.contains(where: \.asksForASecret) }
    }

    /// A sign-in page that knows the person already goes on by itself. After this
    /// many seconds without a change it is one that waits.
    static let passingTime: TimeInterval = 1.5
    /// And after this many looks it is one in any case.
    static let passingLooks = 3

    static func isNeeded(at address: String, fields: [Field]) -> Bool {
        guard isPossible(at: address) else { return false }
        return isSignInHost(address) || fields.contains(where: \.asksForASecret)
    }

    /// Not for a page of this Mac: there a person tests a form of their own,
    /// with values that are no secret.
    static func isPossible(at address: String) -> Bool {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host(percentEncoded: false), !host.isEmpty else { return false }
        return !BrowserPageSite.isLocal(host)
    }

    /// Hosts that only show a sign-in. Their first step asks for a name, before
    /// there is a field for a password.
    static func isSignInHost(_ address: String) -> Bool {
        guard let host = URL(string: address)?.host(percentEncoded: false)?.lowercased() else { return false }
        if hosts.contains(host) { return true }
        return domains.contains { host.hasSuffix("." + $0) } && !publicNames.contains { host.hasPrefix($0 + ".") }
    }

    private static let hosts: Set<String> = [
        "accounts.google.com", "appleid.apple.com", "idmsa.apple.com", "login.live.com", "login.microsoft.com",
        "login.microsoftonline.com", "login.microsoftonline.us", "login.salesforce.com", "login.yahoo.com",
        "signin.aws.amazon.com"
    ]

    /// Every organization has a name of its own under these.
    private static let domains = [
        "auth0.com", "b2clogin.com", "duosecurity.com", "okta.com", "okta-emea.com", "oktapreview.com", "onelogin.com",
        "signin.aws.amazon.com"
    ]

    /// The public pages of those services.
    private static let publicNames = ["www", "community", "developer", "docs", "help", "status", "support", "trust"]

    /// The place of a page without what changes on each visit, so that
    /// "Continue" counts for the page and not for one of its addresses. A
    /// sign-in host is one place: after the sign-in it shows pages of its own.
    static func place(of address: String) -> String {
        guard var parts = URLComponents(string: address) else { return address }
        if isSignInHost(address) { parts.path = "" }
        parts.query = nil
        parts.fragment = nil
        parts.user = nil
        parts.password = nil
        return parts.string ?? address
    }

    /// Reads the fields, also in frames of the same site and in open shadow
    /// trees. It returns no value of a field.
    static let script = """
    (() => {
      const found = [];
      const look = (root, depth) => {
        if (!root || depth > 6 || found.length > 200) return;
        for (const input of root.querySelectorAll('input')) {
          const box = input.getBoundingClientRect();
          const style = (input.ownerDocument.defaultView || window).getComputedStyle(input);
          found.push({
            type: input.type || '',
            autocomplete: (input.getAttribute('autocomplete') || '').toLowerCase(),
            isVisible: (!input.checkVisibility || input.checkVisibility({ opacityProperty: true, visibilityProperty: true }))
              && box.width > 1 && box.height > 1 && style.visibility !== 'hidden'
              && style.display !== 'none' && Number(style.opacity) > 0.05,
            isEnabled: !input.disabled && !input.readOnly
          });
        }
        for (const frame of root.querySelectorAll('iframe, frame')) {
          try { if (frame.getBoundingClientRect().height > 1) look(frame.contentDocument, depth + 1); } catch (_) {}
        }
        for (const element of root.querySelectorAll('*')) if (element.shadowRoot) look(element.shadowRoot, depth + 1);
      };
      look(document, 0);
      return JSON.stringify({
        address: location.href,
        fields: found.filter(field => field.type === 'password' || field.autocomplete.includes('one-time-code'))
      });
    })()
    """

    static func look(fromJSON json: String) -> Look? {
        try? JSONDecoder().decode(Look.self, from: Data(json.utf8))
    }
}
