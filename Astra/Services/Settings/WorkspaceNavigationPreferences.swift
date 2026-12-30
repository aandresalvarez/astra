import Combine
import Foundation
import ASTRACore
import ASTRAModels

/// Whether the window shows the workspace bar, the one-row header and the
/// workspace sections instead of today's sidebar and home. Unset means on in
/// development builds and off elsewhere, so the redesign reaches the people
/// building it before anyone else.
enum WorkspaceNavigationPreferences {
    static let defaultsKey = "astra.workspaceNavigation.enabled.v1"

    static func isEnabled(in defaults: UserDefaults = .standard, channel: AppChannel = .current) -> Bool {
        guard defaults.object(forKey: defaultsKey) != nil else { return channel == .development }
        return defaults.bool(forKey: defaultsKey)
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: defaultsKey)
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    /// Posted when `setEnabled` changes the preference.
    static let didChange = Notification.Name("astra.workspaceNavigation.preferenceChanged")
}

/// The preference as view state: every window follows the switch in Settings
/// without a relaunch.
@MainActor
final class WorkspaceNavigationPreviewModel: ObservableObject {
    @Published private(set) var isEnabled: Bool
    private var observation: AnyCancellable?

    init(
        defaults: UserDefaults = .standard,
        channel: AppChannel = .current,
        notifications: NotificationCenter = .default
    ) {
        isEnabled = WorkspaceNavigationPreferences.isEnabled(in: defaults, channel: channel)
        observation = notifications.publisher(for: WorkspaceNavigationPreferences.didChange)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    let enabled = WorkspaceNavigationPreferences.isEnabled(in: defaults, channel: channel)
                    if self?.isEnabled != enabled { self?.isEnabled = enabled }
                }
            }
    }
}
