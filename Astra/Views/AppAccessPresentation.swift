import CoreGraphics
import SwiftUI

enum AppWindowIDs {
    static let main = "astra-main"
    static let logs = "astra-logs"
    static let usage = "astra-usage"
}

enum AppAccessMenuPresentation {
    static let footerMenuTitle = "ASTRA"
    // Gear, not ellipsis: the menu holds app utilities (Settings, Logs, Usage,
    // updates), and a gear names that; an ellipsis promises only "more…".
    static let footerIconSystemName = "gearshape"
    static let drawerPadding: CGFloat = 6
    static let drawerRowHeight: CGFloat = 36
    static let updateCheckRowHeight: CGFloat = 50
    static let drawerRowSpacing: CGFloat = 2
}

struct AppAccessUpdateCheckPresentation: Equatable {
    let title: String
    let detail: String
    let systemImageName: String
    let showsProgress: Bool
    let isEnabled: Bool

    static func make(
        status: AppUpdateController.Status,
        canCheckForUpdates: Bool,
        appDisplayName: String
    ) -> AppAccessUpdateCheckPresentation {
        let title = "Check for Updates…"

        switch status {
        case .disabled(let reason):
            return AppAccessUpdateCheckPresentation(
                title: "Updates",
                detail: reason,
                systemImageName: "arrow.triangle.2.circlepath",
                showsProgress: false,
                isEnabled: false
            )
        case .idle:
            return AppAccessUpdateCheckPresentation(
                title: title,
                detail: canCheckForUpdates
                    ? "Checks automatically in the background."
                    : "Preparing the update service…",
                systemImageName: "arrow.triangle.2.circlepath",
                showsProgress: false,
                isEnabled: canCheckForUpdates
            )
        case .checking:
            return AppAccessUpdateCheckPresentation(
                title: title,
                detail: "Checking the signed release feed…",
                systemImageName: "arrow.triangle.2.circlepath",
                showsProgress: true,
                isEnabled: false
            )
        case .notAvailable:
            return AppAccessUpdateCheckPresentation(
                title: title,
                detail: "\(appDisplayName) is up to date.",
                systemImageName: "checkmark.circle.fill",
                showsProgress: false,
                isEnabled: canCheckForUpdates
            )
        case .available(let version):
            return AppAccessUpdateCheckPresentation(
                title: title,
                detail: "\(appDisplayName) \(version) is available.",
                systemImageName: "arrow.down.circle.fill",
                showsProgress: false,
                isEnabled: canCheckForUpdates
            )
        case .blocked(let reason), .failed(let reason):
            return AppAccessUpdateCheckPresentation(
                title: title,
                detail: reason,
                systemImageName: "exclamationmark.circle.fill",
                showsProgress: false,
                isEnabled: canCheckForUpdates
            )
        }
    }
}

struct AppearanceTogglePresentation: Equatable {
    let title: String
    let systemImageName: String
    let helpText: String
    let target: AppearancePreference

    static func make(currentColorScheme: ColorScheme) -> AppearanceTogglePresentation {
        let target = AppearancePreference.toggled(from: currentColorScheme)
        return AppearanceTogglePresentation(
            title: "\(target.label) mode",
            systemImageName: target.symbolName,
            helpText: "Switch to \(target.label.lowercased()) mode",
            target: target
        )
    }
}

enum AppAccessDestination: String, CaseIterable, Identifiable {
    case settings
    case logs
    case usage

    var id: String { rawValue }

    var title: String {
        switch self {
        case .settings:
            return "Settings"
        case .logs:
            return "Logs"
        case .usage:
            return "Usage"
        }
    }

    var systemImageName: String {
        switch self {
        case .settings:
            return "gearshape"
        case .logs:
            return "doc.text.magnifyingglass"
        case .usage:
            return "chart.bar.xaxis"
        }
    }

    var helpText: String {
        switch self {
        case .settings:
            return "Open Settings"
        case .logs:
            return "Open Logs"
        case .usage:
            return "Open Usage"
        }
    }
}
