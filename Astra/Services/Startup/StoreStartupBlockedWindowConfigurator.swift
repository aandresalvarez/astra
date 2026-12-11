import AppKit
import SwiftUI

enum StoreStartupBlockedWindowLayout {
    static let preferredContentSize = NSSize(width: 680, height: 340)
    static let minimumContentSize = NSSize(width: 520, height: 300)
    static let maximumContentWidth: CGFloat = 640

    /// The content height that shows `contentHeight` without scrolling: at
    /// least the preferred height, at most what the screen leaves. `nil` when
    /// the window is already tall enough; it only ever grows, so a window the
    /// person made taller is left alone.
    static func fittedContentHeight(
        for contentHeight: CGFloat,
        current: CGFloat,
        available: CGFloat
    ) -> CGFloat? {
        guard contentHeight > 0 else { return nil }
        let target = min(max(contentHeight.rounded(.up), preferredContentSize.height), available)
        return target > current + 0.5 ? target : nil
    }
}

/// Applies recovery-specific sizing to the main scene without constraining the
/// normal workspace window. The startup blocker is hosted by the main
/// `WindowGroup`, whose large default/restored frame is appropriate for the
/// workspace but not for a short recovery message.
struct StoreStartupBlockedWindowConfigurator: NSViewRepresentable {
    /// Height of the recovery content, so its buttons are not left below the
    /// fold of the compact window.
    var contentHeight: CGFloat = 0

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        configureSoon(from: view, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        configureSoon(from: nsView, coordinator: context.coordinator)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.restoreWorkspaceLayoutIfNeeded()
    }

    private func configureSoon(from view: NSView, coordinator: Coordinator) {
        let contentHeight = contentHeight
        DispatchQueue.main.async { [weak view, weak coordinator] in
            guard let view, let coordinator, let window = view.window else { return }
            coordinator.configure(window)
            coordinator.fit(window, toContentHeight: contentHeight)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        private struct WorkspaceWindowState {
            let frame: NSRect
            let contentMinSize: NSSize
            let isRestorable: Bool
        }

        private weak var configuredWindow: NSWindow?
        private var workspaceState: WorkspaceWindowState?

        override init() {
            super.init()
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(applicationWillTerminate),
                name: NSApplication.willTerminateNotification,
                object: nil
            )
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        func configure(_ window: NSWindow) {
            guard configuredWindow !== window else { return }

            restoreWorkspaceLayoutIfNeeded()
            workspaceState = WorkspaceWindowState(
                frame: window.frame,
                contentMinSize: window.contentMinSize,
                isRestorable: window.isRestorable
            )
            Self.applyRecoveryLayout(to: window)
            configuredWindow = window
        }

        /// Grows the recovery window to show all of its content, keeping its
        /// top edge in place and the window on screen. Heights are measured
        /// below the title bar: the main window's content runs under it.
        func fit(
            _ window: NSWindow,
            toContentHeight contentHeight: CGFloat,
            availableContentHeight: CGFloat? = nil
        ) {
            guard configuredWindow === window else { return }
            let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame
            let layoutHeight = window.contentLayoutRect.height
            let titleBarHeight = max(window.frame.height - layoutHeight, 0)
            let available = availableContentHeight
                ?? visibleFrame.map { $0.height - titleBarHeight }
                ?? .greatestFiniteMagnitude
            guard let height = StoreStartupBlockedWindowLayout.fittedContentHeight(
                for: contentHeight,
                current: layoutHeight,
                available: available
            ) else { return }
            var frame = window.frame
            let frameHeight = height + titleBarHeight
            frame.origin.y = frame.maxY - frameHeight
            frame.size.height = frameHeight
            if let visibleFrame, frame.minY < visibleFrame.minY {
                frame.origin.y = visibleFrame.minY
            }
            window.setFrame(frame, display: true)
        }

        static func applyRecoveryLayout(to window: NSWindow) {
            // This is the normal workspace scene, so prevent its temporary
            // recovery geometry from replacing the user's restorable frame.
            window.isRestorable = false
            window.contentMinSize = StoreStartupBlockedWindowLayout.minimumContentSize
            window.setContentSize(StoreStartupBlockedWindowLayout.preferredContentSize)
            window.center()
        }

        func restoreWorkspaceLayoutIfNeeded() {
            guard let window = configuredWindow, let workspaceState else { return }

            configuredWindow = nil
            self.workspaceState = nil
            window.contentMinSize = workspaceState.contentMinSize
            window.setFrame(workspaceState.frame, display: false)
            window.isRestorable = workspaceState.isRestorable
            if workspaceState.isRestorable {
                window.invalidateRestorableState()
            }
        }

        @objc
        private func applicationWillTerminate() {
            restoreWorkspaceLayoutIfNeeded()
        }
    }
}
