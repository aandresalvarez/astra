import Foundation
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

/// Sample capabilities for the tests of "All capabilities" and its pages.
enum CapabilityPagesFixture {
    static func id(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", number))!
    }

    static func places(_ numbers: ClosedRange<Int>) -> [CapabilityPlace] {
        numbers.map { CapabilityPlace(id: id($0), name: "Example \($0)") }
    }

    static func bundled(_ id: String) throws -> PluginPackage {
        try #require(PluginCatalog.builtInPackages.first { $0.id == id })
    }

    /// A capability that somebody else wrote.
    static func package(
        _ id: String = "example-notes", name: String = "Meeting notes", author: String = "example-capabilities"
    ) -> PluginPackage {
        PluginPackage(
            id: id, name: name, icon: "text.bubble", description: "Search the notes of your meetings",
            author: author, category: "Example", tags: [], version: "2.1", skills: [], connectors: [],
            localTools: [], templates: []
        )
    }

    static let addressField = CapabilityConnectionField(key: "address", label: "Address", hint: "", kind: .address)
    static let emailField = CapabilityConnectionField(key: "JIRA_EMAIL", label: "Email", hint: "", kind: .identifier)
    static let tokenField = CapabilityConnectionField(key: "JIRA_API_TOKEN", label: "Token", hint: "", kind: .secret)
    static let projectsField = CapabilityConnectionField(
        key: "JIRA_PROJECTS", label: "Projects", hint: "", kind: .setting, isRequired: false, isList: true
    )
    static let jira = CapabilityConnectionKind(
        id: "jira", name: "Jira", fields: [addressField, emailField, tokenField, projectsField], takesProjects: true
    )
    /// It uses the sign-in of this Mac, so it has only plain settings.
    static let cloud = CapabilityConnectionKind(
        id: "cloud", name: "Cloud",
        fields: [CapabilityConnectionField(key: "GCP_PROJECT", label: "Project", hint: "", kind: .setting, isRequired: false)]
    )

    static func connection(
        _ number: Int, name: String = "Team Jira", onIn: [CapabilityConnectionPlace] = [],
        offIn: [CapabilityConnectionPlace] = [], lastCheck: CapabilityConnectionCheck? = nil
    ) -> CapabilityConnection {
        CapabilityConnection(
            id: id(number), packageID: "jira-workflow", componentID: jira.id, name: name,
            address: "https://team-jira.example.org", onIn: onIn, offIn: offIn, takesProjects: true, lastCheck: lastCheck
        )
    }

    static func entry(
        _ package: PluginPackage = package(), source: String = "example-capabilities",
        kinds: [CapabilityConnectionKind] = [], connections: [CapabilityConnection] = [], onIn: [CapabilityPlace] = [],
        newVersion: CapabilityNewVersion? = nil, isInstalled: Bool = true
    ) -> CapabilityEntry {
        CapabilityEntry(
            id: package.id, name: package.name, detail: package.description, symbolName: package.icon, package: package,
            source: source, version: package.version, newVersion: newVersion, kinds: kinds, connections: connections,
            onIn: onIn, isInstalled: isInstalled
        )
    }
}
