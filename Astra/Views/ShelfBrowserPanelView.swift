import SwiftUI

/// Turns a raw URL into what the address bar shows at rest: a host for web
/// pages, a filename for local files (agent-generated artifacts are almost
/// always `file://…/.astra/tasks/<id>/report.html`, which is noise until
/// shortened), and the raw string for anything else. Pulled out as a pure
/// function so it's unit-testable without standing up the view.
enum ShelfBrowserAddressFormatter {
    static func displayText(for urlString: String) -> String {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "about:blank" else { return "" }
        guard let components = URLComponents(string: trimmed) else { return trimmed }
        switch components.scheme?.lowercased() {
        case "file":
            let name = (components.path as NSString).lastPathComponent
            return name.isEmpty ? trimmed : name
        case "http", "https":
            var host = components.host ?? trimmed
            if host.hasPrefix("www.") { host.removeFirst(4) }
            if let port = components.port {
                host += ":\(port)"
            }
            let path = components.path
            return (path.isEmpty || path == "/") ? host : host + path
        default:
            return trimmed
        }
    }
}

/// Pure state machine for the address field's display/edit lifecycle. The
/// field shows formatted display text at rest and the raw URL while editing,
/// and an in-progress edit must survive focus changes (a Go click can blur
/// the field before the button action runs). Four review rounds proved this
/// logic is too subtle to live inline in the view: every transition is here,
/// exercised directly by unit tests, and the view just forwards events.
struct ShelfBrowserAddressEditModel {
    /// What the field shows of an address at rest.
    let display: (String) -> String
    private(set) var hasPendingEdit = false
    private var focusBaseline: String?
    private var focusBeganWithPendingEdit = false

    init(display: @escaping (String) -> String = ShelfBrowserAddressFormatter.displayText(for:)) {
        self.display = display
    }

    mutating func focusGained(text: inout String, currentURL: String) {
        focusBeganWithPendingEdit = hasPendingEdit
        // Swap the at-rest display form for the raw URL — but never clobber
        // a preserved pending edit.
        if !hasPendingEdit,
           text == display(currentURL) {
            text = currentURL
        }
        focusBaseline = text
    }

    mutating func focusLost(text: inout String, currentURL: String) {
        // "Unchanged since focus began" only means untouched when the focus
        // session STARTED clean; if it started on a pending edit, unchanged
        // text is still that pending edit. Restoring the raw current URL by
        // hand always counts as reverting.
        if text == currentURL || (text == focusBaseline && !focusBeganWithPendingEdit) {
            hasPendingEdit = false
            text = display(currentURL)
        } else {
            hasPendingEdit = true
        }
        focusBaseline = nil
    }

    mutating func navigationCommitted(text: inout String, currentURL: String) {
        hasPendingEdit = false
        text = display(currentURL)
    }

    /// Esc: the address of the page is back, as it is while a person edits it.
    /// Losing the focus after this counts as untouched.
    mutating func reverted(text: inout String, currentURL: String) {
        hasPendingEdit = false
        text = currentURL
    }

    /// What Go/Return should load. At-rest display text (e.g. "report.html")
    /// is not a real URL — submitting it would resolve as a web host — so
    /// untouched at-rest state means "go to the current page". Anything the
    /// user actually typed submits verbatim.
    func submissionTarget(text: String, currentURL: String, isFocused: Bool, hasDisplayablePage: Bool) -> String {
        let isAtRestDisplayText = !isFocused
            && !hasPendingEdit
            && hasDisplayablePage
            && text == display(currentURL)
        return isAtRestDisplayText ? currentURL : text
    }
}

private let shelfBrowserAddressMinimumWidth: CGFloat = 140
private let shelfBrowserCondensedAddressMinimumWidth: CGFloat = 100

struct ShelfBrowserPanelView: View {
    @ObservedObject var session: ShelfBrowserSession
    @Binding var isPresented: Bool
    @Binding var isPinnedToTask: Bool

    @State private var addressText = ""
    @FocusState private var isAddressFocused: Bool
    @State private var isAddressHovered = false
    @State private var addressEditModel = ShelfBrowserAddressEditModel()
    @State private var isControlledTechnicalDetailsExpanded = false
    // Tracks whether the user has seen the Embedded vs Controlled explanation
    // on the empty browser screen. Persists across sessions so the hint only
    // teaches once per install, not every time the shelf is empty.
    @AppStorage("browserEngineHintDismissed") private var engineHintDismissed = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let notice = session.ownershipNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            ShelfBrowserContentView(session: session, isTechnicalDetailsExpanded: $isControlledTechnicalDetailsExpanded) {
                emptyBrowserStartView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .id(ObjectIdentifier(session))
        // No background — parent paints .bar material that extends behind toolbar.
        .onAppear {
            // Re-fires on session swaps too, not just first appearance: the
            // subtree carries .id(ObjectIdentifier(session)), so a new
            // session recreates it and runs this again. The panel's own
            // @State survives that swap, so the edit model must be reset
            // here or a pending-edit flag from the previous session leaks
            // into the new one and misclassifies its at-rest display text.
            addressEditModel = ShelfBrowserAddressEditModel()
            addressText = ShelfBrowserAddressFormatter.displayText(for: session.currentURL)
            session.setPresented(true)
        }
        .onDisappear {
            session.setPresented(false)
        }
        .onChange(of: session.currentURL) { _, newValue in
            if !isAddressFocused {
                addressEditModel.navigationCommitted(text: &addressText, currentURL: newValue)
            }
            // First successful navigation retires the engine-modes hint —
            // by now the user is past the empty-state and has seen the
            // engine chip in the toolbar have context.
            if !newValue.isEmpty {
                engineHintDismissed = true
            }
        }
        // Display/edit lifecycle lives in ShelfBrowserAddressEditModel (see
        // its doc comment); the view only forwards focus events.
        .onChange(of: isAddressFocused) { _, focused in
            if focused {
                addressEditModel.focusGained(text: &addressText, currentURL: session.currentURL)
            } else {
                addressEditModel.focusLost(text: &addressText, currentURL: session.currentURL)
            }
        }
    }

    private var overflowMenu: some View {
        Menu {
            // Mouse/accessibility submit path that survives every layout
            // tier — the condensed and stacked rows drop the inline go
            // button for space, and Return must never be the only way to
            // navigate a typed address. Opening the menu blurs the field,
            // but the pending-edit model preserves the typed text, so go()
            // still submits exactly what's visible.
            Button(action: go) {
                Label("Open address", systemImage: "arrow.right")
            }
            .disabled(addressText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || session.controlledBrowser.isLaunching)

            ShelfBrowserOpenOutsideButton(session: session)

            Divider()

            Toggle(isOn: $isPinnedToTask) {
                Label(
                    "Pin to task",
                    systemImage: isPinnedToTask ? "pin.fill" : "pin"
                )
            }

            Divider()

            Toggle(isOn: agentControlOverflowBinding) {
                Label(
                    "Agent control",
                    systemImage: session.isAgentBridgeEnabled ? "lock.open.fill" : "lock.fill"
                )
            }

            Divider()

            Button {
                session.copyBridgeEndpointToPasteboard()
            } label: {
                Label("Copy bridge URL", systemImage: "doc.on.doc")
            }
            .disabled(session.bridgeEndpoint == nil)
        } label: {
            Image(systemName: "ellipsis")
                .font(Stanford.ui(13, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.82))
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(ShelfToolbarButtonStyle())
        .fixedSize()
        .help("Browser options")
    }

    private var agentControlOverflowBinding: Binding<Bool> {
        Binding(
            get: { session.isAgentBridgeEnabled },
            set: { session.setAgentBridgeEnabled($0, source: "overflow_menu") }
        )
    }

    // ViewThatFits is the mechanism, not GeometryReader+PreferenceKey: it lets
    // SwiftUI's own layout pass pick the row that fits, synchronously, in one
    // frame. The previous approach measured its own width via a background
    // GeometryReader and pushed it through a PreferenceKey, which needs an
    // extra pass to propagate — in this panel that pass never landed, so the
    // toolbar was permanently stuck on its `@State` initial value regardless
    // of actual width. ViewThatFits has no such second pass to miss.
    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            toolbarRow
            condensedToolbarRow
            stackedToolbarRow
        }
        .padding(.horizontal, ShelfChrome.barHorizontalPadding)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: ShelfChrome.toolbarHeight)
    }

    private var toolbarRow: some View {
        HStack(spacing: 6) {
            navigationButtonGroup
            engineAgentChip(showsLabel: true)
            addressField
                .frame(minWidth: shelfBrowserAddressMinimumWidth, maxWidth: .infinity)
                .layoutPriority(1)
            goButton
            overflowMenu
        }
        .frame(maxWidth: .infinity)
    }

    // Middle tier: still one row, but the chip collapses to its icon (+dot)
    // and the go arrow drops (Return submits; it's a convenience, not the
    // only path). Degrading element-by-element keeps the bar a single row
    // down to roughly the shelf's minimum width instead of jumping to two
    // rows the moment the full row stops fitting.
    private var condensedToolbarRow: some View {
        HStack(spacing: 6) {
            navigationButtonGroup
            engineAgentChip(showsLabel: false)
            addressField
                .frame(minWidth: shelfBrowserCondensedAddressMinimumWidth, maxWidth: .infinity)
                .layoutPriority(1)
            overflowMenu
        }
        .frame(maxWidth: .infinity)
    }

    private var stackedToolbarRow: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                navigationButtonGroup
                engineAgentChip(showsLabel: true)
                Spacer(minLength: 0)
                overflowMenu
            }
            addressField
                .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity)
    }

    /// One control for engine choice and agent-bridge status, replacing what
    /// used to be a segmented switcher outside the field plus a separate
    /// badge and status dot inside it — three indicators for two facts.
    /// `showsLabel: false` collapses it to icon+dot for narrow widths.
    private func engineAgentChip(showsLabel: Bool) -> some View {
        Menu {
            ShelfBrowserEnginePicker(session: session)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: session.engine.symbolName)
                    .font(Stanford.ui(11, weight: .semibold))
                if showsLabel {
                    Text(session.engine.label)
                        .font(Stanford.caption(11).weight(.semibold))
                        .lineLimit(1)
                }
                if session.isAgentBridgeEnabled {
                    BridgeStatusDot(isReady: session.bridgeEndpoint != nil)
                }
            }
            .foregroundStyle(engineModeTint)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(BrowserEngineMenuButtonStyle(tint: engineModeTint))
        .fixedSize()
        .help(engineChipHelp)
        .accessibilityLabel("Browser engine: \(session.engine.label)")
    }

    private var engineChipHelp: String {
        guard session.isAgentBridgeEnabled else { return session.engine.addressHelp }
        return session.engine.addressHelp + (session.bridgeEndpoint != nil ? " Agent control is ready." : " Agent control is starting.")
    }

    // Back leads (most-used control in any browser), forward only takes
    // space when there's somewhere to go, reload/stop always trails.
    private var navigationButtonGroup: some View {
        HStack(spacing: 1) {
            ShelfBrowserToolbarButton(
                systemImage: "chevron.left", help: session.canGoBack ? "Back" : "No previous page",
                isDisabled: !session.canGoBack, action: session.goBack
            )
            if session.canGoForward {
                ShelfBrowserToolbarButton(systemImage: "chevron.right", help: "Forward", action: session.goForward)
            }
            ShelfBrowserReloadButton(session: session)
        }
        .fixedSize()
    }

    private var addressField: some View {
        let shape = RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
        return HStack(spacing: 8) {
            Image(systemName: addressFieldIcon)
                .font(Stanford.ui(11, weight: .semibold))
                .foregroundStyle(addressFieldIconTint)
                .frame(width: 14)
                .animation(.easeOut(duration: 0.18), value: addressFieldIcon)

            TextField("Search or enter website", text: $addressText)
                .textFieldStyle(.plain)
                .font(Stanford.ui(12, weight: .medium))
                .focused($isAddressFocused)
                .onSubmit(go)

            if !addressText.isEmpty && isAddressFocused {
                Button {
                    addressText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(Stanford.ui(11, weight: .semibold))
                        .foregroundStyle(.secondary.opacity(0.7))
                }
                .buttonStyle(.plain)
                .help("Clear address")
            }

            // Quiet reminder that Return submits, now that there's no
            // always-visible Go button doing that job visually.
            if isAddressFocused && addressText != session.currentURL && !addressText.isEmpty {
                Text("return")
                    .font(Stanford.caption(9).weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .stroke(Stanford.borderRest, lineWidth: 1)
                    )
            }

            // Copying the page URL had no path in the toolbar at all before
            // (only "Copy bridge URL" buried in the overflow menu). Surface
            // it on hover, at rest, when there's actually a URL to copy.
            if !isAddressFocused && isAddressHovered && hasDisplayablePage {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(session.currentURL, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(Stanford.ui(11, weight: .semibold))
                        .foregroundStyle(.secondary.opacity(0.7))
                }
                .buttonStyle(.plain)
                .help("Copy link")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(minHeight: 30)
        .background(shape.fill(addressFieldFill))
        .overlay(shape.stroke(addressFieldStroke, lineWidth: isAddressFocused ? Stanford.strokeFocusWidth : 1))
        .contentShape(shape)
        .onHover { isAddressHovered = $0 }
        .onTapGesture { isAddressFocused = true }
        .animation(.easeOut(duration: 0.16), value: isAddressFocused)
        .animation(.easeOut(duration: 0.14), value: isAddressHovered)
        .animation(.easeOut(duration: 0.14), value: addressText.isEmpty)
    }

    private var engineModeTint: Color {
        session.isUsingControlledBrowser ? Stanford.lagunita : .secondary
    }

    private var addressFieldIcon: String {
        if hasDisplayablePage && !isAddressFocused {
            return session.currentURL.lowercased().hasPrefix("https://") ? "lock.fill" : "globe"
        }
        return "magnifyingglass"
    }

    private var addressFieldIconTint: Color {
        if hasDisplayablePage && !isAddressFocused && session.currentURL.lowercased().hasPrefix("https://") {
            return Stanford.statusHealthy
        }
        return isAddressFocused ? Stanford.lagunita : .secondary
    }

    private var addressFieldFill: Color {
        if isAddressFocused { return Stanford.cardBackground }
        if isAddressHovered { return Stanford.cardBackground }
        return ShelfChrome.contentSurface
    }

    private var addressFieldStroke: Color {
        if isAddressFocused { return Stanford.lagunita.opacity(Stanford.strokeFocus) }
        if isAddressHovered { return Color.primary.opacity(Stanford.strokeActive) }
        return Stanford.borderRest
    }

    // A quiet icon button, not a filled accent one — Return already submits
    // (see the inline "return" hint in the field), so this exists for mouse
    // and accessibility users rather than to announce itself as the primary
    // action. A solid red button was the loudest thing in the whole window.
    private var goButton: some View {
        ShelfBrowserToolbarButton(
            systemImage: "arrow.right",
            help: "Go to address",
            isDisabled: addressText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || session.controlledBrowser.isLaunching,
            action: go
        )
    }

    private var emptyBrowserStartView: some View {
        // No card chrome, no shadow — the empty state speaks for itself.
        // Content is centered as a single column with generous spacing.
        VStack(spacing: 28) {
            VStack(spacing: 14) {
                Image(systemName: "globe")
                    .font(.system(size: 44, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Stanford.lagunita)

                VStack(spacing: 6) {
                    Text("Open a Website")
                        .font(Stanford.heading(20))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                    Text("Type a URL above or jump to a quick link.")
                        .font(Stanford.caption(12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    quickLink("Outlook", url: "https://outlook.office.com/mail/", systemImage: "envelope.fill", tint: Stanford.sky)
                    quickLink("Google Drive", url: "https://drive.google.com/", systemImage: "folder.fill", tint: Stanford.paloAltoGreen)
                }

                VStack(spacing: 10) {
                    quickLink("Outlook", url: "https://outlook.office.com/mail/", systemImage: "envelope.fill", tint: Stanford.sky)
                    quickLink("Google Drive", url: "https://drive.google.com/", systemImage: "folder.fill", tint: Stanford.paloAltoGreen)
                }
            }

            if !engineHintDismissed {
                engineComparisonHint
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: 420)
    }

    /// Inline first-run explanation of the two browser engines. Dismissible,
    /// and auto-hides after the user actually loads a page (since by then
    /// they've started using the shelf and the labels are no longer cryptic).
    private var engineComparisonHint: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Text("ENGINE MODES")
                    .font(Stanford.caption(10).weight(.semibold))
                    .tracking(0.5)
                    .foregroundStyle(.tertiary)

                Spacer(minLength: 0)

                Button {
                    engineHintDismissed = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Hide this hint")
            }

            VStack(alignment: .leading, spacing: 10) {
                engineHintRow(
                    title: "Embedded",
                    body: "Fast WebKit view inside this panel."
                )
                engineHintRow(
                    title: "Controlled",
                    body: "Full Chromium profile the agent can drive."
                )
            }
        }
        .padding(14)
        .background(Color.primary.opacity(Stanford.fillSoft))
        .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
    }

    private func engineHintRow(title: String, body: String) -> some View {
        // `.top` (not `.firstTextBaseline`): a baseline-aligned HStack that can hold selectable
        // `Text` live-locks SwiftUI's layout engine. Keep `.top`. See MarkdownTextView in TaskMainView.
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(Stanford.caption(11).weight(.semibold))
                .foregroundStyle(.primary)
                .frame(width: 78, alignment: .leading)
            Text(body)
                .font(Stanford.caption(11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private var hasDisplayablePage: Bool { session.hasDisplayablePage }

    private func quickLink(_ title: String, url: String, systemImage: String, tint: Color) -> some View {
        Button {
            addressText = url
            session.load(url, source: "quick_link")
        } label: {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(Stanford.ui(12, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 16)
                Text(title)
                    .font(Stanford.ui(13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(BrowserQuickLinkButtonStyle(tint: tint))
    }

    private func go() {
        let target = addressEditModel.submissionTarget(
            text: addressText,
            currentURL: session.currentURL,
            isFocused: isAddressFocused,
            hasDisplayablePage: hasDisplayablePage
        )
        session.load(target, source: "address_bar")
        isAddressFocused = false
    }
}

// Compact status indicator that lives at the trailing edge of the URL field. A
// pulsing sky dot while the bridge is starting, a calm green dot once the agent
// is ready. The text label and dedicated status row were removed in favor of
// this single inline dot.
private struct BridgeStatusDot: View {
    let isReady: Bool
    @State private var isPulsing = false

    var body: some View {
        Circle()
            .fill(isReady ? Stanford.statusHealthy : Stanford.statusInfo)
            .frame(width: 7, height: 7)
            .scaleEffect(isReady ? 1.0 : (isPulsing ? 1.25 : 0.85))
            .opacity(isReady ? 1.0 : (isPulsing ? 1.0 : 0.55))
            .help(isReady ? "Agent ready" : "Bridge starting")
            .onAppear { startPulseIfNeeded() }
            .onChange(of: isReady) { _, ready in
                if ready {
                    isPulsing = false
                } else {
                    startPulseIfNeeded()
                }
            }
    }

    private func startPulseIfNeeded() {
        guard !isReady else { return }
        withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
            isPulsing = true
        }
    }
}

// Ghost button used in the browser toolbar (back, forward, refresh, external link, close).
// Transparent at rest, lightly tinted on hover, slightly tinted on press, with a small scale dip.
private struct BrowserEngineMenuButtonStyle: ButtonStyle {
    let tint: Color
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: ShelfChrome.controlRadius, style: .continuous)
        configuration.label
            .padding(.horizontal, 9)
            .frame(minHeight: 30)
            .background(shape.fill(backgroundFill(isPressed: configuration.isPressed)))
            .overlay(shape.stroke(tint.opacity(Stanford.strokeActive), lineWidth: 1))
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.55)
    }

    private func backgroundFill(isPressed: Bool) -> Color {
        if isPressed { return tint.opacity(Stanford.fillTintPressed) }
        return tint.opacity(Stanford.fillTint)
    }
}

// Quick-link button for the empty-state suggestions. Soft card by default,
// gains a tinted wash on hover that previews the destination's brand color.
private struct BrowserQuickLinkButtonStyle: ButtonStyle {
    let tint: Color
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        BrowserQuickLinkContent(
            configuration: configuration,
            tint: tint,
            isEnabled: isEnabled
        )
    }
}

private struct BrowserQuickLinkContent: View {
    let configuration: ButtonStyle.Configuration
    let tint: Color
    let isEnabled: Bool
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Stanford.radiusSmall, style: .continuous)
        configuration.label
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(shape.fill(backgroundFill))
            .overlay(shape.stroke(strokeColor, lineWidth: 1))
            .contentShape(shape)
            .onHover { hovering in
                guard isEnabled else { return }
                isHovered = hovering
            }
            .animation(.easeOut(duration: 0.14), value: isHovered)
    }

    private var backgroundFill: Color {
        if configuration.isPressed { return tint.opacity(Stanford.fillTintPressed) }
        if isHovered { return tint.opacity(Stanford.fillTint) }
        return ShelfChrome.raisedSurface
    }

    private var strokeColor: Color {
        if configuration.isPressed || isHovered { return tint.opacity(Stanford.strokeActive) }
        return Stanford.borderRest
    }
}
