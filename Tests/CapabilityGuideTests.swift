import Foundation
import Testing
import ASTRACore
@testable import ASTRA

/// The words about a capability are promises, so they are compared with the
/// code that keeps them.
@Suite("What ASTRA says about capabilities")
struct CapabilityGuideTests {
    private typealias Fixture = CapabilityPagesFixture

    @Test("A rule that says Ask is true in Ask and not in Auto")
    func rules() {
        // Every action outside ASTRA has the same rule today. If one gets its
        // own, the words in the guide have to change with it.
        for kind in ExternalActionKind.allCases {
            #expect(ExternalActionPolicy.asksUser(for: kind, level: .review), "\(kind)")
            #expect(!ExternalActionPolicy.asksUser(for: kind, level: .autonomous), "\(kind)")
        }
        for (id, guide) in CapabilityGuide.bundled {
            for action in guide.actions {
                #expect(action.rule != "Always", "\(id)")
                #expect(CapabilityGuide.Rule.onlyInAsk.contains(action.rule) == action.rule.hasPrefix("In Ask"), "\(id)")
            }
            #expect(!guide.actionsDetail.isEmpty, "\(id)")
        }
    }

    @Test("Only a capability that ASTRA ships has a guide")
    func bundledOnly() throws {
        for id in CapabilityGuide.bundled.keys {
            let package = try Fixture.bundled(id)
            #expect(CapabilityGuide.guide(for: package) != nil, "\(id)")
        }
        // The same ID from somewhere else is somebody else's work.
        #expect(CapabilityGuide.guide(for: Fixture.package("jira-workflow", name: "Jira")) == nil)
        #expect(AllCapabilitiesContent.summary(of: Fixture.entry()) == "Search the notes of your meetings")
    }

    @Test("“Tasks never see it” is said only of a key that ASTRA keeps for itself")
    func keys() {
        for service in ["jira", "redcap", "github", "custom", ""] {
            let stays = HostControlPlaneMCPProjection.brokerOwnsConnectorConfiguration(service)
            let texts = [
                CapabilityKeyCopy.detail(serviceType: service),
                CapabilityKeyCopy.beforeSaving(serviceType: service, keyTitle: "API token"),
                CapabilityKeyCopy.summary(serviceTypes: [service])
            ]
            for text in texts { #expect(text.contains("never see") == stays, "\(service): \(text)") }
        }
        #expect(CapabilityKeyCopy.staysInASTRA(serviceType: "jira"))
        #expect(CapabilityKeyCopy.staysInASTRA(serviceType: "redcap"))
        #expect(!CapabilityKeyCopy.staysInASTRA(serviceType: "custom"))
        // One key that tasks get is enough to not promise it for all.
        #expect(!CapabilityKeyCopy.summary(serviceTypes: ["jira", "custom"]).contains("never see"))
        #expect(CapabilityKeyCopy.beforeSaving(serviceType: "jira", keyTitle: "API token").hasPrefix("The API token"))
        #expect(CapabilityKeyCopy.beforeSaving(serviceType: "redcap", keyTitle: "Project token").hasPrefix("The project token"))
    }

    // MARK: Removal

    private func connectionRemoval(
        _ names: [String], hasKeys: Bool = true, turnsOff: [CapabilityRemoval.TurnedOff] = []
    ) -> CapabilityRemoval {
        CapabilityRemoval(name: "Team Jira", scope: .connection(
            PluginAccountDeletionScope(
                accountID: Fixture.id(1), workspaces: names.map { .init(id: UUID(), name: $0) }
            ), of: "jira-workflow"
        ), hasKeys: hasKeys, turnsOff: turnsOff)
    }

    @Test("The question before a removal names who loses it, and says that access is not revoked")
    func removalOfAConnection() {
        let question = connectionRemoval(["Example site", "Example reports"]).question
        #expect(question.hasPrefix("Remove Team Jira? Example reports and Example site lose it."))
        #expect(question.contains("deleted from your Keychain"))
        #expect(question.contains("until you revoke them there"))
        #expect(connectionRemoval(["Example site"]).question.contains("Example site loses it."))
        #expect(!connectionRemoval([]).question.contains("lose"))
        #expect(!question.contains("turned off"))
    }

    @Test("The question says what goes off with the connection, and nothing of keys that it does not have")
    func removalOfTheLastConnection() {
        let question = connectionRemoval(
            ["Example site", "Example reports"], hasKeys: false,
            turnsOff: [.init(name: "Google Cloud", workspaces: ["Example site"])]
        ).question
        #expect(question.contains("Google Cloud is turned off in Example site, where no other connection of it is on."))
        #expect(!question.contains("Keychain") && !question.contains("revoke"))
        #expect(question.contains("Its settings are deleted."))
    }

    @Test("A capability that is removed leaves its connections and keys")
    func removalOfACapability() {
        let entry = PluginRemovalScope.WorkspaceEntry(
            id: UUID(), name: "Example site", activations: [], legacyVersion: nil, legacyEnabled: true
        )
        func question(_ workspaces: [PluginRemovalScope.WorkspaceEntry]) -> String {
            CapabilityRemoval(
                name: "Jira", scope: .capability(PluginRemovalScope(pluginID: "jira-workflow", workspaces: workspaces))
            ).question
        }
        #expect(question([entry]).hasPrefix("Remove Jira from ASTRA? Example site loses it. Its settings there are deleted."))
        #expect(question([entry]).contains("Its connections and their keys stay."))
        #expect(!question([]).contains("there"))
    }

    @Test("A long list of workspaces ends with how many more there are")
    func manyWorkspaces() {
        #expect(CapabilityRemoval.places([]) == nil)
        #expect(CapabilityRemoval.places(["B", "A", "C"]) == "A, B and C")
        #expect(CapabilityRemoval.places(["A", "B", "C", "D"], limit: 3) == "A, B, C and 1 more workspace")
        let names = (1...25).map { "Example \($0)" }
        #expect(CapabilityRemoval.places(names)?.hasSuffix("Example 6 and 19 more workspaces") == true)
    }

    // MARK: Checks

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()
    private static let now = calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 12))!

    private func text(_ result: CapabilityConnectionCheck.Result, hoursAgo: Double) -> String {
        ConnectionCheckText.text(
            for: CapabilityConnectionCheck(result: result, date: Self.now.addingTimeInterval(-hoursAgo * 3_600)),
            now: Self.now, calendar: Self.calendar, locale: Locale(identifier: "en_US")
        )
    }

    @Test("A check says what it found and when")
    func checks() {
        #expect(ConnectionCheckText.text(for: nil) == "Not checked yet.")
        #expect(text(.works, hoursAgo: 0) == "Works. Checked just now.")
        // The space before AM is a narrow one.
        #expect(text(.works, hoursAgo: 2).hasPrefix("Works. Checked today at 10:00"))
        #expect(text(.works, hoursAgo: 26).hasPrefix("Works. Checked yesterday at 10:00"))
        #expect(text(.works, hoursAgo: 24 * 10) == "Works. Checked on Jun 5, 2026.")
        #expect(!text(.noAnswer, hoursAgo: 2).contains("Works"))
    }

    @Test("No answer is not a failure of the key, and an unread key is never called saved")
    func states() {
        func check(_ result: CapabilityConnectionCheck.Result) -> CapabilityConnectionCheck {
            CapabilityConnectionCheck(result: result, date: Self.now)
        }
        #expect(ConnectionCheckText.mark(for: nil) == .unknown)
        #expect(ConnectionCheckText.mark(for: check(.works)) == .works)
        #expect(ConnectionCheckText.mark(for: check(.noAnswer)) == .unknown)
        #expect(ConnectionCheckText.mark(for: check(.keyRefused)) == .needsYou)

        #expect(ConnectionCheckText.keyState(check(.works)).isSaved)
        #expect(ConnectionCheckText.keyState(check(.noAnswer)).isSaved)
        #expect(ConnectionCheckText.keyState(check(.keyRefused), need: .key).isSaved)
        #expect(ConnectionCheckText.keyState(check(.keyMissing)).isMissing)
        // The workspace on screen found it after the last check of the page.
        #expect(ConnectionCheckText.keyState(check(.works), need: .key).isMissing)
        for state in [
            ConnectionCheckText.keyState(nil), ConnectionCheckText.keyState(nil, canCheck: false),
            ConnectionCheckText.keyState(check(.keyUnreadable)), ConnectionCheckText.keyState(check(.works), need: .keyUnreadable)
        ] { #expect(!state.isSaved && !state.isMissing) }
    }
}
