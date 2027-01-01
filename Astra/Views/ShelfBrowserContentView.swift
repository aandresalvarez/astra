import SwiftUI
import WebKit

/// What a browser shows under its toolbar: the web page, or the state of the
/// controlled browser. The panel of a task and the pages of a workspace share it.
struct ShelfBrowserContentView<Empty: View>: View {
    @ObservedObject var session: ShelfBrowserSession
    @Binding var isTechnicalDetailsExpanded: Bool
    /// In place of the web page before there is one.
    @ViewBuilder let empty: () -> Empty

    var body: some View {
        ZStack(alignment: .top) {
            if session.isUsingControlledBrowser {
                ShelfBrowserControlledView(
                    session: session, isControlledTechnicalDetailsExpanded: $isTechnicalDetailsExpanded
                )
            } else {
                embeddedBrowser
            }

            // Thin top progress bar replaces the old status-row linear progress.
            if session.isLoading && !session.isUsingControlledBrowser {
                ProgressView(value: max(0.05, min(session.estimatedProgress, 1)))
                    .progressViewStyle(.linear)
                    .tint(Stanford.lagunita)
                    .frame(height: 2)
                    .frame(maxWidth: .infinity, alignment: .top)
                    .zIndex(1)
            }

            if shouldShowGoogleEditorEmbeddedWarning {
                googleEditorEmbeddedWarning
                    .padding(.top, 10)
                    .padding(.horizontal, 14)
                    .zIndex(2)
            }
        }
        .id(session.engine)
    }

    @ViewBuilder
    private var embeddedBrowser: some View {
        if !session.hasDisplayablePage && !session.isLoading {
            ZStack {
                Stanford.panelBackground
                empty()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ShelfBrowserWebView(session: session)
                .id(webViewID)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// A page can get another web view while it is on screen: after it slept, and
    /// with the sign-ins of another site.
    private var webViewID: ObjectIdentifier {
        session.isPage ? ObjectIdentifier(session.webView) : ObjectIdentifier(session)
    }

    private var shouldShowGoogleEditorEmbeddedWarning: Bool {
        !session.isUsingControlledBrowser && session.isGoogleWorkspaceEditor
    }

    private var googleEditorEmbeddedWarning: some View {
        HStack(spacing: 10) {
            Image(systemName: "rectangle.connected.to.line.below")
                .font(Stanford.ui(13, weight: .semibold))
                .foregroundStyle(Stanford.statusWarn)
                .frame(width: 20, height: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text("Google editor detected")
                    .font(Stanford.caption(12).weight(.semibold))
                Text("Use Controlled mode for reliable clicks, shortcuts, and canvas editing.")
                    .font(Stanford.caption(11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            Button {
                session.launchControlledBrowser()
            } label: {
                Label("Use Controlled", systemImage: "globe.badge.chevron.backward")
            }
            .buttonStyle(StanfordButtonStyle(isPrimary: false))
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Stanford.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                .stroke(Stanford.statusWarn.opacity(Stanford.strokeActive), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.08), radius: 12, x: 0, y: 5)
    }
}

private struct ShelfBrowserWebView: NSViewRepresentable {
    @ObservedObject var session: ShelfBrowserSession

    func makeNSView(context: Context) -> NSView {
        session.isPage ? WorkspacePageBox(session.webView) : session.webView
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Keeps Esc in the page. When the page has no use for the key, WebKit hands on
/// the command to cancel, and the window gives that to the button with this key:
/// the one that stops the open task.
final class WorkspacePageBox: NSView {
    init(_ content: NSView) {
        super.init(frame: content.frame)
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func cancelOperation(_ sender: Any?) {}
}
