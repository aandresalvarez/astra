import SwiftUI

// The controls that the panel of a task and the page of a workspace share.

struct ShelfBrowserToolbarButton: View {
    let systemImage: String
    let help: String
    var isDisabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(Stanford.ui(13, weight: .semibold))
                .foregroundStyle(isDisabled ? Color.secondary.opacity(0.45) : Color.primary.opacity(0.82))
        }
        .buttonStyle(ShelfToolbarButtonStyle())
        .disabled(isDisabled)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Loads the page again, or stops it while it loads.
struct ShelfBrowserReloadButton: View {
    @ObservedObject var session: ShelfBrowserSession

    var body: some View {
        ShelfBrowserToolbarButton(
            systemImage: session.isLoading ? "xmark" : "arrow.clockwise",
            help: help,
            isDisabled: !session.isLoading && !session.hasDisplayablePage
        ) {
            if session.isLoading {
                session.isUsingControlledBrowser ? session.stopControlledBrowser() : session.stopLoading()
            } else {
                session.reload()
            }
        }
    }

    private var help: String {
        if session.isLoading {
            return session.isUsingControlledBrowser ? "Cancel opening controlled browser" : "Stop loading"
        }
        return session.currentURL.isEmpty ? "No page to reload" : "Reload"
    }
}

/// The page in the browser of the Mac, or the window of the controlled one. For
/// a menu.
struct ShelfBrowserOpenOutsideButton: View {
    @ObservedObject var session: ShelfBrowserSession

    var body: some View {
        Button {
            session.openExternal()
        } label: {
            Label(
                session.isUsingControlledBrowser ? "Show controlled browser window" : "Open in default browser",
                systemImage: "arrow.up.forward.square"
            )
        }
        .disabled(!session.hasDisplayablePage && !session.isUsingControlledBrowser)
    }
}

/// For a menu.
struct ShelfBrowserEnginePicker: View {
    @ObservedObject var session: ShelfBrowserSession

    var body: some View {
        Picker("Browser engine", selection: $session.engine) {
            ForEach(ShelfBrowserEngine.allCases) { engine in
                Label(engine.label, systemImage: engine.symbolName)
                    .tag(engine)
            }
        }
    }
}

extension ShelfBrowserEngine {
    var symbolName: String {
        switch self {
        case .embedded: "safari"
        case .controlled: "globe.badge.chevron.backward"
        }
    }

    var addressHelp: String {
        switch self {
        case .embedded: "The address opens in the embedded WebKit browser."
        case .controlled: "The address opens in the controlled Chromium profile."
        }
    }
}
