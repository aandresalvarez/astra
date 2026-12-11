import AppKit
import SwiftUI

/// AppKit cancels `terminate:` without asking the app delegate while any
/// window shows a sheet whose `preventsApplicationTerminationWhenModal` is
/// true, which is the default. The first-run setup sheet cannot be
/// dismissed, so it made ⌘Q, the Quit menu item, Dock › Quit and quit Apple
/// Events all fail ("User canceled", -128): only Force Quit ended ASTRA.
/// Clearing the flag on the window that hosts this view lets a quit reach
/// `applicationShouldTerminate`, which still drains running work first.
struct ApplicationTerminationWhileModalAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> AnchorView {
        AnchorView()
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {
        nsView.allowTermination()
    }

    final class AnchorView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            allowTermination()
        }

        func allowTermination() {
            window?.preventsApplicationTerminationWhenModal = false
        }
    }
}

extension View {
    /// Lets the app quit while this view's window is shown as a sheet or
    /// modal window. Use it on sheets that must stay up until the user acts.
    func allowsApplicationTerminationWhileModal() -> some View {
        background(
            ApplicationTerminationWhileModalAnchor()
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        )
    }
}
