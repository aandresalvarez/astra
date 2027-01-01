import Foundation
import ASTRACore

/// What ASTRA says about the capabilities that come with it. The rules are the
/// ones the code enforces, for the two levels a task can have:
///
/// - Ask and Custom ask before every action outside ASTRA. Auto never asks
///   (`ExternalActionPolicy`), so a rule that holds only in Ask says so.
/// - The first use of a saved key in a task asks too, also to read.
///
/// `CapabilityGuideTests` compares them with the policy. A capability that
/// somebody else wrote has no guide: ASTRA does not know what it does.
struct CapabilityGuide: Equatable, Sendable {
    struct Action: Equatable, Sendable {
        let title: String
        let rule: String
    }

    enum Rule {
        static let free = "Without asking"
        static let allowsConnection = "In Ask, you allow the connection first"
        static let allowsAction = "In Ask, you allow it first"
        static let allowsCommands = "In Ask, you allow the commands first"
        static let approvesText = "In Ask, you approve the text first"
        static let approvesEach = "In Ask, you approve each one first"
        static let toFile = "Saved to a file of the task"
        static let never = "Never"

        static let onlyInAsk: Set<String> = [
            allowsConnection, allowsAction, allowsCommands, approvesText, approvesEach
        ]
    }

    /// What it is for, in one line of the list.
    let summary: String
    let actions: [Action]
    /// Examples of requests. They only guide: nothing starts from them.
    let examples: [String]
    /// The program that keeps the sign-in on this Mac.
    var signInProgram: String?

    /// Says once what the rules leave out.
    var actionsDetail: String {
        actions.contains { Rule.onlyInAsk.contains($0.rule) } ? "A task in Auto does not ask" : ""
    }

    static func guide(for package: PluginPackage) -> CapabilityGuide? {
        guard package.sourceMetadata?.kind == "built-in" else { return nil }
        return bundled[package.id]
    }

    static let bundled: [String: CapabilityGuide] = [
        "github-workflow": CapabilityGuide(
            summary: "Read code and pull requests, and write reviews",
            actions: [
                Action(title: "Read code, issues and pull requests", rule: Rule.free),
                Action(title: "Post a review", rule: Rule.approvesText),
                Action(title: "Comment, or change a pull request", rule: Rule.allowsAction)
            ],
            examples: [
                "Review this pull request, and say what you would change.",
                "Find why the checks of my pull request fail.",
                "List the pull requests that wait for my review."
            ],
            signInProgram: "gh"
        ),
        "gcloud-workflow": CapabilityGuide(
            summary: "Run queries, read tables and manage resources",
            actions: [
                Action(title: "Run queries and read tables", rule: Rule.allowsCommands),
                Action(title: "Deploy, change access or delete", rule: Rule.allowsCommands)
            ],
            examples: [
                "List the tables of this dataset, and say what each one is for.",
                "Count the rows of each table, and compare them with last month.",
                "Find the queries that cost the most this week."
            ],
            signInProgram: "gcloud"
        ),
        "jira-workflow": CapabilityGuide(
            summary: "Read tickets, and create or change them",
            actions: [
                Action(title: "Search and read tickets", rule: Rule.allowsConnection),
                Action(title: "Create a ticket, comment, or change its fields or status", rule: Rule.approvesEach),
                Action(title: "Delete a ticket", rule: Rule.never)
            ],
            examples: [
                "Summarize the tickets that changed this week, and say which ones need a reply.",
                "Read this ticket, and draft a reply.",
                "Find what is late in the current sprint."
            ]
        ),
        "redcap-workflow": CapabilityGuide(
            summary: "Read the forms and records of a project",
            actions: [
                Action(title: "Read the forms and fields of a project", rule: Rule.allowsConnection),
                Action(title: "Export records and reports", rule: Rule.toFile),
                Action(title: "Change records", rule: Rule.never)
            ],
            examples: [
                "Describe the forms of this project.",
                "Export the records of the last visit to a file.",
                "Compare the data dictionary with the last export."
            ]
        )
    ]
}

/// Where the keys of a connection go.
enum CapabilityKeyCopy {
    /// ASTRA itself makes the calls to some services, so their keys stay with
    /// it. A task that uses any other connection gets its keys.
    static func staysInASTRA(serviceType: String) -> Bool {
        HostControlPlaneMCPProjection.brokerOwnsConnectorConfiguration(serviceType)
    }

    static func detail(serviceType: String) -> String {
        staysInASTRA(serviceType: serviceType)
            ? "Kept in your Keychain. Tasks never see it."
            : "Kept in your Keychain. A task that uses this connection gets it."
    }

    /// The same, for all the keys of a capability.
    static func summary(serviceTypes: [String]) -> String {
        serviceTypes.allSatisfy(staysInASTRA)
            ? "In your Keychain. Tasks never see them."
            : "In your Keychain. A task that uses a connection gets its keys."
    }

    static func beforeSaving(serviceType: String, keyTitle: String) -> String {
        let name = keyTitle.prefix(1).lowercased() + keyTitle.dropFirst()
        let shown = keyTitle.hasPrefix("API") ? keyTitle : name
        return staysInASTRA(serviceType: serviceType)
            ? "The \(shown) goes to your Keychain. Tasks never see it."
            : "The \(shown) goes to your Keychain. A task that uses this connection gets it."
    }
}
