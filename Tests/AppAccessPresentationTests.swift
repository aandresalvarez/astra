import Foundation
import Testing
@testable import ASTRA

@Suite("App Access Presentation")
struct AppAccessPresentationTests {
    @Test("App access destinations stay ordered by daily utility")
    func appAccessDestinationsStayOrderedByDailyUtility() {
        #expect(AppAccessDestination.allCases == [.settings, .logs, .usage])
        #expect(AppAccessDestination.allCases.map(\.title) == ["Settings", "Logs", "Usage"])
        #expect(AppAccessDestination.allCases.map(\.systemImageName) == [
            "gearshape",
            "doc.text.magnifyingglass",
            "chart.bar.xaxis"
        ])
    }

    @Test("Appearance shortcut presents the opposite rendered mode")
    func appearanceShortcutPresentsOppositeRenderedMode() {
        let fromLight = AppearanceTogglePresentation.make(currentColorScheme: .light)
        #expect(fromLight.title == "Dark mode")
        #expect(fromLight.systemImageName == "moon.fill")
        #expect(fromLight.target == .dark)

        let fromDark = AppearanceTogglePresentation.make(currentColorScheme: .dark)
        #expect(fromDark.title == "Light mode")
        #expect(fromDark.systemImageName == "sun.max.fill")
        #expect(fromDark.target == .light)
    }

    @Test("Update check presentation communicates the complete lifecycle")
    func updateCheckPresentationCommunicatesCompleteLifecycle() {
        let idle = AppAccessUpdateCheckPresentation.make(
            status: .idle,
            canCheckForUpdates: true,
            appDisplayName: "ASTRA"
        )
        #expect(idle.detail == "Checks automatically in the background.")
        #expect(idle.isEnabled)

        let checking = AppAccessUpdateCheckPresentation.make(
            status: .checking,
            canCheckForUpdates: false,
            appDisplayName: "ASTRA"
        )
        #expect(checking.detail == "Checking the signed release feed…")
        #expect(checking.showsProgress)
        #expect(!checking.isEnabled)

        let current = AppAccessUpdateCheckPresentation.make(
            status: .notAvailable,
            canCheckForUpdates: true,
            appDisplayName: "ASTRA"
        )
        #expect(current.detail == "ASTRA is up to date.")
        #expect(current.systemImageName == "checkmark.circle.fill")
        #expect(current.isEnabled)

        let available = AppAccessUpdateCheckPresentation.make(
            status: .available(version: "0.1.30"),
            canCheckForUpdates: true,
            appDisplayName: "ASTRA"
        )
        #expect(available.detail == "ASTRA 0.1.30 is available.")

        let disabled = AppAccessUpdateCheckPresentation.make(
            status: .disabled("App updates are disabled for ASTRA Dev."),
            canCheckForUpdates: false,
            appDisplayName: "ASTRA Dev"
        )
        #expect(disabled.title == "Updates")
        #expect(disabled.detail == "App updates are disabled for ASTRA Dev.")
        #expect(!disabled.isEnabled)
    }

    @Test("App utility windows use stable scene identifiers")
    func appUtilityWindowsUseStableSceneIdentifiers() {
        #expect(AppWindowIDs.main == "astra-main")
        #expect(AppWindowIDs.logs == "astra-logs")
        #expect(AppWindowIDs.usage == "astra-usage")
    }

    @Test("Main window commands replace SwiftUI new-item scene discovery")
    func mainWindowCommandsReplaceSwiftUINewItemSceneDiscovery() throws {
        let sourceURL = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Astra/ASTRAApp.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        func matches(_ pattern: String) -> Bool {
            source.range(of: pattern, options: .regularExpression) != nil
        }

        #expect(matches(#"WindowGroup\s*\(\s*AppChannel\.current\.displayName\s*,\s*id:\s*AppWindowIDs\.main\s*\)"#))
        #expect(matches(#"CommandGroup\s*\(\s*replacing:\s*\.newItem\s*\)"#))
        #expect(!matches(#"CommandGroup\s*\(\s*after:\s*\.newItem\s*\)"#))
        #expect(matches(#"openWindow\s*\(\s*id:\s*AppWindowIDs\.main\s*\)"#))
    }

    @Test("The menu at the bottom of the bar owns the manual update check")
    func barMenuOwnsManualUpdateCheck() throws {
        let appMenu = try source("Astra/ASTRAApp.swift")
        let barMenu = try source("Astra/Views/Navigation/WorkspaceBarFooter.swift")

        #expect(AppAccessMenuPresentation.footerMenuTitle == "ASTRA")
        // Gear (VS Code's Manage-menu pattern: the button opens a menu that
        // itself contains Settings): an ellipsis promises only "more…".
        #expect(AppAccessMenuPresentation.footerIconSystemName == "gearshape")
        #expect(barMenu.contains("appUpdateController.checkForUpdates()"))
        #expect(barMenu.contains(".accessibilityIdentifier(\"AppAccessMenuItem.checkForUpdates\")"))
        #expect(barMenu.contains("detail: update.detail"))
        // The bar never hides, so an update that is ready needs no second place.
        #expect(barMenu.contains("if appUpdateController.shouldShowUpdateButton"))
        #expect(barMenu.contains(".accessibilityIdentifier(\"AppAccessAvailableUpdateButton\")"))
        #expect(!appMenu.contains("CheckForUpdatesMenuItem"))
        #expect(!appMenu.contains("CommandGroup(after: .appInfo)"))
    }

    private func source(_ path: String) throws -> String {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appending(path: path), encoding: .utf8)
    }
}
