import Foundation
import ASTRACore

/// The words of one field of a connection. ASTRA has its own for the services
/// it ships; the others keep what their author wrote.
struct ConnectionFieldWords: Equatable, Sendable {
    let title: String
    let detail: String
    let prompt: String

    static func words(for field: CapabilityConnectionField, serviceType: String) -> ConnectionFieldWords {
        switch (field.kind, field.key, serviceType.lowercased()) {
        case (.address, _, "jira"):
            ConnectionFieldWords(
                title: "Jira address", detail: "What you see in the browser when you open Jira",
                prompt: "For example: company.atlassian.net"
            )
        case (.address, _, "redcap"):
            ConnectionFieldWords(
                title: "REDCap address", detail: "The address of its API. It ends in /api/.",
                prompt: "For example: redcap.example.org/api/"
            )
        case (.address, _, _):
            ConnectionFieldWords(
                title: "Address", detail: "The address of the service", prompt: "For example: service.example.org"
            )
        case (_, "JIRA_EMAIL", _):
            ConnectionFieldWords(
                title: "Email", detail: "The account that you use in Jira", prompt: "you@company.org"
            )
        case (_, "JIRA_API_TOKEN", _):
            ConnectionFieldWords(
                title: "API token", detail: "Create it in your Atlassian account, under Security",
                prompt: "Paste the token"
            )
        case (_, "REDCAP_API_TOKEN", _):
            ConnectionFieldWords(
                title: "Project token", detail: "In REDCap, open your project and copy it from API",
                prompt: "Paste the token"
            )
        case (_, "JIRA_PROJECTS", _):
            ConnectionFieldWords(
                title: "Projects", detail: "The ones tasks should use. A workspace can name others.",
                prompt: "For example: ENG, OPS"
            )
        case (_, "GCP_PROJECT", _):
            ConnectionFieldWords(
                title: "Default project", detail: "Tasks use it when you name no other", prompt: "For example: my-project"
            )
        case (_, "GCP_REGION", _):
            ConnectionFieldWords(
                title: "Default region", detail: "Tasks use it when you name no other", prompt: "For example: us-central1"
            )
        default:
            ConnectionFieldWords(
                title: field.label, detail: field.hint, prompt: field.kind == .secret ? "Paste the value" : ""
            )
        }
    }
}

enum ConnectionAddress {
    /// People paste what the browser shows: without the scheme, or with the
    /// page they were on. Only the sites of Atlassian are known to have nothing
    /// that matters after the host.
    static func complete(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        let full = text.contains("://") ? text : "https://\(text)"
        guard let parts = URLComponents(string: full), let scheme = parts.scheme, let host = parts.host,
              host.lowercased().hasSuffix(".atlassian.net") else { return full }
        return "\(scheme)://\(host)"
    }

    /// The address as a person reads it in a list.
    static func shown(_ address: String) -> String {
        var shown = address
        for scheme in ["https://", "http://"] where shown.lowercased().hasPrefix(scheme) {
            shown.removeFirst(scheme.count)
        }
        while shown.hasSuffix("/") { shown.removeLast() }
        return shown
    }
}

extension CapabilityEntry {
    /// The components that ask for an account of their own. Google Cloud has
    /// one that does not: it uses the sign-in of this Mac.
    var accountKinds: [CapabilityConnectionKind] {
        kinds.filter { $0.fields.contains { $0.kind != .setting } }
    }

    /// Whether its page lists connections. More than one is always listed, so
    /// that none of them is out of reach.
    var listsConnections: Bool { !accountKinds.isEmpty || connections.count > 1 }

    func kind(of connection: CapabilityConnection) -> CapabilityConnectionKind? {
        kinds.first { $0.id == connection.componentID }
    }

    /// The line under a connection: why no task gets it, where it goes, or
    /// what tells it from another one with the same name.
    func line(for connection: CapabilityConnection) -> String {
        if let obstacle = connection.obstacle { return obstacle.sentence }
        if !connection.address.isEmpty { return ConnectionAddress.shown(connection.address) }
        if connection.canCheck { return ConnectionCheckText.text(for: connection.lastCheck) }
        let settings = kind(of: connection)?.fields.filter { $0.kind == .setting } ?? []
        return settings.lazy.compactMap { connection.settings[$0.key] }.first { !$0.isEmpty } ?? ""
    }

    /// What the service of a connection is, for the rules about its key.
    func serviceType(ofComponent id: String) -> String {
        package.connectors.first { CapabilityResourceOrigin.componentID(for: $0) == id }?.serviceType ?? ""
    }
}

extension CapabilityWorkspaceRef {
    init(_ place: CapabilityPlace) {
        self.init(id: place.id, name: place.name, tile: place.tile, isArchived: place.isArchived)
    }

    init(_ place: CapabilityConnectionPlace) { self.init(place.workspace) }
}
