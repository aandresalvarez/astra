import SwiftUI

/// The state of the controlled browser: it has a window of its own, so the shelf
/// says what it does and has the buttons for it.
struct ShelfBrowserControlledView: View {
    @ObservedObject var session: ShelfBrowserSession
    @Binding var isControlledTechnicalDetailsExpanded: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                controlledBrowserHero
                if !session.isPage {
                    controlledAgentControlCard
                } else if let issue = session.agentControlPermissionIssue {
                    controlledAgentControlPermissionGuide(issue: issue)
                }
                controlledBrowserActions
                if shouldShowControlledLaunchProgress {
                    controlledLaunchProgress
                }

                if let error = session.controlledBrowser.lastErrorMessage {
                    controlledBrowserNotice(
                        title: "Last error",
                        message: error,
                        systemImage: "exclamationmark.triangle.fill",
                        tint: Stanford.statusError
                    )
                }

                controlledCurrentPageCard
                controlledTechnicalDetails
            }
            .padding(18)
            .frame(maxWidth: 860, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ShelfChrome.contentSurface)
        .task {
            await session.enqueueOwnedOperation { await session.refreshControlledBrowserStatus() }.value
        }
    }

    /// Whether this view says what the agent can do here. For a page of the shelf
    /// the strip under its address says it, and the person gives the page to a
    /// task instead of turning "Agent control" on.
    private var isLinkedToAgent: Bool { session.isAgentBridgeEnabled && !session.isPage }

    private var shouldShowControlledLaunchProgress: Bool {
        switch session.controlledBrowser.runState {
        case .idle, .launching, .stopped, .waitingForProfile, .failed:
            return true
        case .running, .attached:
            return isLinkedToAgent && session.bridgeEndpoint == nil
        }
    }

    private var controlledBrowserHero: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                        .fill(controlledBrowserTint.opacity(Stanford.fillTint))
                    Image(systemName: controlledHeroIcon)
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(controlledBrowserTint)
                }
                .frame(width: 44, height: 44)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(controlledHeroTitle)
                            .font(Stanford.heading(18))
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                        statusBadge(session.controlledBrowser.runState.label, tint: controlledBrowserTint)
                    }

                    Text(controlledHeroSubtitle)
                        .font(Stanford.caption(12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)
            }

            controlledUserFlow
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ShelfChrome.raisedSurface)
        .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous)
                .stroke(controlledBrowserTint.opacity(Stanford.strokeActive), lineWidth: 1)
        )
    }

    private var controlledAgentControlCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: session.isAgentBridgeEnabled ? "cursorarrow.rays" : "lock.fill")
                    .font(Stanford.ui(14, weight: .semibold))
                    .foregroundStyle(controlledTaskFlowTint)
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 3) {
                    // Dropped the "On"/"Off" status badge — the toggle on the
                    // right already communicates state. Two indicators for the
                    // same thing was noise.
                    Text("Agent control")
                        .font(Stanford.caption(13).weight(.semibold))
                    Text(agentControlCardMessage)
                        .font(Stanford.caption(12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Toggle("", isOn: agentControlPanelBinding)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(controlledTaskFlowTint)
                    .help(session.isAgentBridgeEnabled ? "Turn off Agent control" : "Turn on Agent control")
            }

            if let issue = session.agentControlPermissionIssue {
                controlledAgentControlPermissionGuide(issue: issue)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ShelfChrome.raisedSurface)
        .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
        .overlay(
            // Neutral subtle border so this card doesn't compete with the
            // hero card above (which legitimately gets a tinted border to
            // signal the overall connection state).
            RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                .stroke(Stanford.borderRest, lineWidth: 1)
        )
    }

    private func controlledAgentControlPermissionGuide(issue: MacOSPermissionIssue) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()

            HStack(alignment: .top, spacing: 10) {
                Image(systemName: issue.systemImage)
                    .font(Stanford.ui(13, weight: .semibold))
                    .foregroundStyle(Stanford.statusInfo)
                    .frame(width: 22, height: 22)

                VStack(alignment: .leading, spacing: 4) {
                    Text(issue.title)
                        .font(Stanford.caption(12).weight(.semibold))
                    Text(issue.message)
                        .font(Stanford.caption(12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    openPermissionSettingsButton(issue: issue)
                    checkPermissionAgainButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    openPermissionSettingsButton(issue: issue)
                    checkPermissionAgainButton
                }
            }
        }
        .padding(10)
        .background(Stanford.statusInfo.opacity(Stanford.fillTint))
        .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusSmall, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Stanford.radiusSmall, style: .continuous)
                .stroke(Stanford.statusInfo.opacity(Stanford.strokeRest), lineWidth: 1)
        )
    }

    private func openPermissionSettingsButton(issue: MacOSPermissionIssue) -> some View {
        Button {
            session.openAgentControlPrivacySettings()
        } label: {
            Label(issue.actionTitle, systemImage: "gearshape")
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .buttonStyle(StanfordButtonStyle(isPrimary: false))
        .controlSize(.small)
    }

    private var checkPermissionAgainButton: some View {
        Button {
            session.enqueueOwnedOperation { await session.checkAgentControlPermissionAgain() }
        } label: {
            Label("Check Again", systemImage: "arrow.clockwise")
                .lineLimit(1)
        }
        .buttonStyle(StanfordButtonStyle(isPrimary: true))
        .controlSize(.small)
    }

    private var controlledBrowserActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                controlledPrimaryButton
                controlledRefreshButton
                controlledStopButton
            }

            VStack(alignment: .leading, spacing: 8) {
                controlledPrimaryButton
                HStack(spacing: 8) {
                    controlledRefreshButton
                    controlledStopButton
                }
            }
        }
    }

    private var controlledUserFlow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                controlledFlowPill(
                    "Browser",
                    value: controlledBrowserFlowValue,
                    systemImage: "macwindow",
                    tint: controlledBrowserTint
                )
                controlledFlowPill(
                    "Page",
                    value: hasDisplayablePage ? "Open" : "No page",
                    systemImage: "doc.text.magnifyingglass",
                    tint: hasDisplayablePage ? Stanford.statusHealthy : .secondary
                )
                if !session.isPage {
                    controlledFlowPill(
                        "Task",
                        value: controlledTaskFlowValue,
                        systemImage: session.isAgentBridgeEnabled ? "cursorarrow.rays" : "lock.fill",
                        tint: controlledTaskFlowTint
                    )
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                controlledFlowPill(
                    "Browser",
                    value: controlledBrowserFlowValue,
                    systemImage: "macwindow",
                    tint: controlledBrowserTint
                )
                controlledFlowPill(
                    "Page",
                    value: hasDisplayablePage ? "Open" : "No page",
                    systemImage: "doc.text.magnifyingglass",
                    tint: hasDisplayablePage ? Stanford.statusHealthy : .secondary
                )
                if !session.isPage {
                    controlledFlowPill(
                        "Task",
                        value: controlledTaskFlowValue,
                        systemImage: session.isAgentBridgeEnabled ? "cursorarrow.rays" : "lock.fill",
                        tint: controlledTaskFlowTint
                    )
                }
            }
        }
    }

    private func controlledFlowPill(_ title: String, value: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 7) {
            Image(systemName: systemImage)
                .font(Stanford.ui(12, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 16)
            Text(title)
                .font(Stanford.caption(11).weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(Stanford.caption(11).weight(.semibold))
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(tint.opacity(Stanford.fillTint))
        .clipShape(Capsule())
    }

    private var controlledPrimaryButton: some View {
        Button(action: controlledPrimaryAction) {
            Label(controlledPrimaryActionTitle, systemImage: controlledPrimaryActionIcon)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .buttonStyle(StanfordButtonStyle(isPrimary: controlledPrimaryButtonIsPrimary))
        .disabled(session.controlledBrowser.isLaunching)
    }

    private var controlledRefreshButton: some View {
        Button {
            session.enqueueOwnedOperation { await session.refreshControlledBrowserStatus() }
        } label: {
            Label(session.controlledBrowser.runState == .failed ? "Retry" : "Check status", systemImage: "arrow.clockwise")
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .buttonStyle(StanfordButtonStyle(isPrimary: false))
        .disabled(session.controlledBrowser.isLaunching)
    }

    private var controlledStopButton: some View {
        // Outlined instead of solid red — pulling the "danger" attention down
        // a notch so it sits as a peer of Show Chrome / Check status, not as
        // the visual centerpiece of the action row.
        Button {
            session.stopControlledBrowser()
        } label: {
            Label("Stop control", systemImage: "stop.fill")
                .font(Stanford.body(15).weight(.medium))
                .foregroundStyle(Stanford.failed)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .overlay(
                    RoundedRectangle(cornerRadius: Stanford.radiusSmall, style: .continuous)
                        .stroke(Stanford.failed.opacity(Stanford.strokeFocus), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(!session.controlledBrowser.isRunning)
        .opacity(session.controlledBrowser.isRunning ? 1 : 0.5)
        .help("Stop the controlled Chromium profile and disconnect task control")
    }

    private var controlledLaunchProgress: some View {
        VStack(spacing: 0) {
            controlledStageRow(
                title: "Browser",
                detail: controlledBrowserStageDetail,
                state: controlledBrowserStageState
            )

            diagnosticDivider

            controlledStageRow(
                title: "DevTools",
                detail: devToolsDetail,
                state: controlledDevToolsStageState
            )

            if !session.isPage {
                diagnosticDivider

                controlledStageRow(
                    title: "Shelf bridge",
                    detail: bridgeDiagnosticDetail,
                    state: controlledBridgeStageState
                )

                diagnosticDivider

                controlledStageRow(
                    title: "Agent access",
                    detail: agentAccessDetail,
                    state: controlledAgentStageState
                )
            }
        }
        .background(ShelfChrome.raisedSurface)
        .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                .stroke(Stanford.borderRest, lineWidth: 1)
        )
    }

    private func controlledStageRow(title: String, detail: String, state: ControlledStageState) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: state.systemImage)
                .font(Stanford.ui(13, weight: .semibold))
                .foregroundStyle(state.tint)
                .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(Stanford.caption(12).weight(.semibold))
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: 8)
                    Text(state.label)
                        .font(Stanford.caption(11).weight(.semibold))
                        .foregroundStyle(state.tint)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }

                Text(detail)
                    .font(Stanford.caption(12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
        .padding(12)
    }

    private var controlledBrowserDiagnostics: some View {
        VStack(spacing: 0) {
            diagnosticRow(
                title: "Browser",
                value: browserDiagnosticValue,
                detail: browserDiagnosticDetail,
                systemImage: session.controlledBrowser.runState.systemImage,
                tint: controlledBrowserTint
            )

            diagnosticDivider

            if !session.isPage {
                diagnosticRow(
                    title: "Shelf bridge",
                    value: bridgeDiagnosticValue,
                    detail: bridgeDiagnosticDetail,
                    systemImage: bridgeDiagnosticIcon,
                    tint: bridgeDiagnosticTint,
                    monospacedDetail: session.bridgeEndpoint != nil
                )

                diagnosticDivider

                diagnosticRow(
                    title: "Agent access",
                    value: agentAccessValue,
                    detail: agentAccessDetail,
                    systemImage: session.isAgentBridgeEnabled ? "lock.open.fill" : "lock.fill",
                    tint: session.isAgentBridgeEnabled ? Stanford.statusHealthy : Stanford.statusWarn
                )

                diagnosticDivider
            }

            diagnosticRow(
                title: "DevTools",
                value: devToolsValue,
                detail: devToolsDetail,
                systemImage: "network",
                tint: session.controlledBrowser.debugPort == nil ? .secondary : Stanford.statusInfo,
                monospacedDetail: session.controlledBrowser.debugPort != nil
            )

            diagnosticDivider

            diagnosticRow(
                title: "Profile",
                value: "Isolated",
                detail: session.controlledBrowser.profilePath,
                systemImage: "person.crop.square",
                tint: Stanford.lagunita,
                monospacedDetail: true
            )
        }
        .background(ShelfChrome.raisedSurface)
        .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                .stroke(Stanford.borderRest, lineWidth: 1)
        )
    }

    private var controlledCurrentPageCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(Stanford.ui(13, weight: .semibold))
                    .foregroundStyle(hasDisplayablePage ? Stanford.statusHealthy : .secondary)
                    .frame(width: 22, height: 22)

                VStack(alignment: .leading, spacing: 4) {
                    Text(currentPageTitle)
                        .font(Stanford.caption(12).weight(.semibold))
                    Text(controlledCurrentPageMessage)
                        .font(Stanford.caption(12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Only show the page-title row when we actually have a page; the
            // previous "No page loaded yet" string echoed the header above and
            // read as redundant.
            if hasDisplayablePage {
                if !session.pageTitle.isEmpty {
                    Text(session.pageTitle)
                        .font(Stanford.caption(13).weight(.semibold))
                        .lineLimit(2)
                }

                if !session.currentURL.isEmpty {
                    Text(session.currentURL)
                        .font(Stanford.mono(11))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ShelfChrome.raisedSurface)
        .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                .stroke(Stanford.borderRest, lineWidth: 1)
        )
    }

    private var controlledTechnicalDetails: some View {
        VStack(spacing: 8) {
            Button {
                withAnimation(disclosureAnimation) {
                    isControlledTechnicalDetailsExpanded.toggle()
                }
            } label: {
                controlledTechnicalDetailsLabel
            }
            .buttonStyle(.plain)

            if isControlledTechnicalDetailsExpanded {
                controlledBrowserDiagnostics
            }
        }
    }

    private var controlledTechnicalDetailsLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: "wrench.and.screwdriver")
                .font(Stanford.ui(12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text("Technical details")
                .font(Stanford.caption(12).weight(.semibold))
            Spacer(minLength: 8)
            Text(controlledTechnicalSummary)
                .font(Stanford.caption(11).weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: isControlledTechnicalDetailsExpanded ? "chevron.up" : "chevron.down")
                .font(Stanford.ui(10, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(ShelfChrome.raisedSurface)
        .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                .stroke(Stanford.borderRest, lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
        .help(isControlledTechnicalDetailsExpanded ? "Hide technical details" : "Show technical details")
    }

    private var diagnosticDivider: some View {
        Divider()
            .padding(.leading, 42)
    }

    private func diagnosticRow(
        title: String,
        value: String,
        detail: String,
        systemImage: String,
        tint: Color,
        monospacedDetail: Bool = false
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .font(Stanford.ui(13, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(Stanford.caption(12).weight(.semibold))
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: 8)
                    Text(value)
                        .font(Stanford.caption(11).weight(.semibold))
                        .foregroundStyle(tint)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .minimumScaleFactor(0.82)
                }

                Text(detail)
                    .font(monospacedDetail ? Stanford.mono(11) : Stanford.caption(12))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
        .padding(12)
    }

    private func controlledBrowserNotice(title: String, message: String, systemImage: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .font(Stanford.ui(13, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(Stanford.caption(12).weight(.semibold))
                Text(message)
                    .font(Stanford.caption(12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(Stanford.fillTint))
        .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                .stroke(tint.opacity(Stanford.strokeActive), lineWidth: 1)
        )
    }

    private func statusBadge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(Stanford.caption(10).weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(Stanford.fillTint))
            .clipShape(Capsule())
    }

    private var controlledHeroIcon: String {
        if session.controlledBrowser.runState == .waitingForProfile { return "hourglass" }
        if session.controlledBrowser.runState == .failed {
            return "exclamationmark.triangle.fill"
        }
        if session.controlledBrowser.isRunning {
            return isLinkedToAgent ? "cursorarrow.rays" : "macwindow"
        }
        if session.controlledBrowser.isLaunching {
            return "arrow.triangle.2.circlepath"
        }
        return "globe.badge.chevron.backward"
    }

    private var controlledHeroTitle: String {
        if session.controlledBrowser.runState == .waitingForProfile { return "Waiting for the shared browser profile" }
        if session.controlledBrowser.runState == .stopped { return "Browser control disconnected" }
        if session.controlledBrowser.runState == .failed {
            return "Browser control needs attention"
        }
        if session.controlledBrowser.isRunning && isLinkedToAgent {
            return "ASTRA can use this browser"
        }
        if session.controlledBrowser.isRunning {
            return "Browser is open"
        }
        if session.controlledBrowser.isLaunching {
            return "Opening controlled browser"
        }
        return "Controlled browser is off"
    }

    private var controlledHeroSubtitle: String {
        if [.failed, .waitingForProfile, .stopped].contains(session.controlledBrowser.runState) {
            return session.controlledBrowser.lastErrorMessage ?? session.controlledBrowser.statusMessage
        }
        if session.controlledBrowser.isRunning && isLinkedToAgent {
            return controlledReadStatusMessage
        }
        if session.controlledBrowser.isRunning && session.isPage {
            return "This page is in a Chrome window of its own."
        }
        if session.controlledBrowser.isRunning {
            return "Turn on Agent control when you want the task to read or operate this page."
        }
        if session.controlledBrowser.isLaunching {
            return session.isPage
                ? "ASTRA is starting Chrome." : "ASTRA is starting Chrome and linking it to this task."
        }
        return "Use this for signed-in or canvas-heavy pages like Google Docs, Jira, or internal tools."
    }

    private var controlledBrowserFlowValue: String {
        switch session.controlledBrowser.runState {
        case .running, .attached:
            return "Ready"
        case .launching:
            return "Opening"
        case .waitingForProfile:
            return "Waiting"
        case .failed:
            return "Failed"
        case .idle:
            return "Off"
        case .stopped:
            return "Disconnected"
        }
    }

    private var controlledTaskFlowValue: String {
        guard session.isAgentBridgeEnabled else { return "Off" }
        if session.boundTaskID != nil {
            return session.bridgeEndpoint == nil ? "Starting" : "Linked"
        }
        return "Waiting"
    }

    private var controlledTaskFlowTint: Color {
        guard session.isAgentBridgeEnabled else { return Stanford.statusWarn }
        return session.boundTaskID == nil || session.bridgeEndpoint == nil ? Stanford.statusInfo : Stanford.statusHealthy
    }

    private var agentControlCardMessage: String {
        guard session.isAgentBridgeEnabled else {
            return "The page stays visible, but tasks cannot read or operate it."
        }
        if session.boundTaskID == nil {
            return "The next task message will link to this page when it starts."
        }
        if session.bridgeEndpoint == nil {
            return "ASTRA is preparing local browser access for this task."
        }
        guard session.controlledBrowser.isRunning else {
            return "Agent control is enabled. This task can use Chrome once its own browser connection is ready."
        }
        return "This task can inspect and operate the current Chrome page."
    }

    private var currentPageTitle: String {
        if session.isPage { return hasDisplayablePage ? "Current page" : "No page yet" }
        return hasDisplayablePage ? "Browser context for this task" : "No page linked yet"
    }

    private var controlledCurrentPageMessage: String {
        if hasDisplayablePage && isLinkedToAgent {
            return controlledReadStatusMessage
        }
        if hasDisplayablePage && session.isPage {
            return "The page is open in Chrome."
        }
        if hasDisplayablePage {
            return "The page is open in Chrome. Agent control is currently off."
        }
        return "Open a page in Chrome or enter a URL above."
    }

    private var controlledReadStatusMessage: String {
        guard hasDisplayablePage else {
            return "Open a page in Chrome or enter a URL above."
        }
        guard session.isAgentBridgeEnabled else {
            return "Turn on Agent control when you want the task to inspect or operate this page."
        }
        guard readURLMatchesCurrentPage(session.lastPageReadURL, session.currentURL),
              let coverage = session.lastPageReadCoverage else {
            return "The current task can operate this page. Content readability will be verified when the task reads it."
        }
        switch coverage {
        case "full":
            return "ASTRA verified a full readable page snapshot for this task."
        case "partial":
            return "ASTRA can read part of this page. Check read-page warnings; site-specific helpers may be required."
        default:
            return "ASTRA could not verify readable page content yet. The task can still use browser controls."
        }
    }

    private func readURLMatchesCurrentPage(_ readURL: String?, _ currentURL: String) -> Bool {
        guard let readURL, !readURL.isEmpty else { return false }
        if readURL == currentURL {
            return true
        }
        return urlWithoutFragment(readURL) == urlWithoutFragment(currentURL)
    }

    private func urlWithoutFragment(_ value: String) -> String {
        guard var components = URLComponents(string: value) else { return value }
        components.fragment = nil
        return components.string ?? value
    }

    private var controlledTechnicalSummary: String {
        var readyCount = 0
        if session.controlledBrowser.isRunning { readyCount += 1 }
        if session.bridgeEndpoint != nil { readyCount += 1 }
        if session.isAgentBridgeEnabled && session.boundTaskID != nil { readyCount += 1 }
        if session.controlledBrowser.runState == .waitingForProfile { return "Profile reserved" }
        if session.controlledBrowser.runState == .failed { return "Connection failed" }
        if session.isPage { return session.controlledBrowser.isRunning ? "Connected" : "Not connected" }
        return "\(readyCount)/3 ready"
    }

    private func controlledPrimaryAction() {
        if session.controlledBrowser.isRunning {
            session.openExternal()
        } else {
            session.launchControlledBrowser()
        }
    }

    private var controlledPrimaryActionTitle: String {
        if session.controlledBrowser.runState == .waitingForProfile { return "Retry opening" }
        if session.controlledBrowser.isLaunching { return "Opening..." }
        if session.controlledBrowser.isRunning { return "Show Chrome" }
        return "Open Browser"
    }

    private var controlledPrimaryActionIcon: String {
        if session.controlledBrowser.isLaunching { return "arrow.triangle.2.circlepath" }
        if session.controlledBrowser.isRunning { return "macwindow" }
        return "play.fill"
    }

    private var controlledPrimaryButtonIsPrimary: Bool {
        !session.controlledBrowser.isRunning
    }

    private var controlledBrowserTint: Color {
        switch session.controlledBrowser.runState {
        case .running, .attached:
            return Stanford.statusHealthy
        case .launching:
            return Stanford.statusInfo
        case .waitingForProfile:
            return Stanford.statusWarn
        case .failed:
            return Stanford.statusError
        case .idle, .stopped:
            return .secondary
        }
    }

    private var controlledBrowserStageState: ControlledStageState {
        switch session.controlledBrowser.runState {
        case .running, .attached:
            return .ready("Connected")
        case .launching:
            return .active("Opening")
        case .waitingForProfile:
            return .waiting("Profile reserved")
        case .failed:
            return .failed("Failed")
        case .idle:
            return .waiting("Not started")
        case .stopped:
            return .waiting("Disconnected")
        }
    }

    private var controlledDevToolsStageState: ControlledStageState {
        if session.controlledBrowser.debugPort != nil {
            return .ready("Connected")
        }
        if session.controlledBrowser.isLaunching {
            return .active("Waiting")
        }
        if session.controlledBrowser.runState == .failed {
            return .failed("Unavailable")
        }
        return .waiting("No process")
    }

    private var controlledBridgeStageState: ControlledStageState {
        guard session.isAgentBridgeEnabled else { return .waiting("Off") }
        if session.bridgeEndpoint != nil {
            return .ready("Ready")
        }
        return .active("Starting")
    }

    private var controlledAgentStageState: ControlledStageState {
        guard session.isAgentBridgeEnabled else { return .waiting("Off") }
        return session.boundTaskID == nil ? .active("Pending link") : .ready("Linked")
    }

    private var controlledBrowserStageDetail: String {
        switch session.controlledBrowser.runState {
        case .running, .attached:
            return "\(session.controlledBrowser.browserName ?? "Chromium") is reachable from ASTRA."
        case .launching:
            return session.controlledBrowser.statusMessage
        case .waitingForProfile, .failed:
            return session.controlledBrowser.lastErrorMessage ?? session.controlledBrowser.statusMessage
        case .idle:
            return "Launch the isolated Chromium profile or enter a URL above."
        case .stopped:
            return session.controlledBrowser.statusMessage
        }
    }

    private var browserDiagnosticValue: String {
        session.controlledBrowser.runState.label
    }

    private var browserDiagnosticDetail: String {
        if session.controlledBrowser.isLaunching {
            return "Opening the isolated Chromium profile and waiting for the localhost DevTools endpoint."
        }
        if session.controlledBrowser.isRunning {
            return "\(session.controlledBrowser.browserName ?? "Chromium") is reachable from ASTRA."
        }
        return session.controlledBrowser.statusMessage
    }

    private var bridgeDiagnosticValue: String {
        guard session.isAgentBridgeEnabled else { return "Disabled" }
        guard session.bridgeEndpoint != nil else { return "Starting" }
        return "Ready"
    }

    private var bridgeDiagnosticDetail: String {
        guard session.isAgentBridgeEnabled else {
            return "Agent control is off. Agents cannot inspect or operate this browser."
        }
        guard let endpoint = session.bridgeEndpoint else {
            return "Waiting for the local Shelf bridge server to publish an endpoint."
        }
        return endpoint
    }

    private var bridgeDiagnosticIcon: String {
        guard session.isAgentBridgeEnabled else { return "lock.fill" }
        return session.bridgeEndpoint == nil ? "antenna.radiowaves.left.and.right" : "point.3.connected.trianglepath.dotted"
    }

    private var bridgeDiagnosticTint: Color {
        guard session.isAgentBridgeEnabled else { return Stanford.statusWarn }
        return session.bridgeEndpoint == nil ? Stanford.statusInfo : Stanford.statusHealthy
    }

    private var agentAccessValue: String {
        session.isAgentBridgeEnabled ? "Enabled" : "Off"
    }

    private var agentAccessDetail: String {
        guard session.isAgentBridgeEnabled else {
            return "Turn Agent control on to let the linked task use the bridge."
        }
        if let taskID = session.boundTaskID {
            return "Linked to this task thread: \(taskID.uuidString)"
        }
        return "This browser will link to the task when the new chat is created."
    }

    private var devToolsValue: String {
        if let processID = session.controlledBrowser.processID {
            return "PID \(processID)"
        }
        return "No process"
    }

    private var devToolsDetail: String {
        var parts: [String] = []
        if let debugPort = session.controlledBrowser.debugPort {
            parts.append("DevTools http://127.0.0.1:\(debugPort)")
        }
        if let processID = session.controlledBrowser.processID {
            parts.append("Process \(processID)")
        }
        if parts.isEmpty {
            return "No controlled Chromium process is connected yet."
        }
        return parts.joined(separator: "  ")
    }

    private var agentControlPanelBinding: Binding<Bool> {
        Binding(
            get: { session.isAgentBridgeEnabled },
            set: { session.setAgentBridgeEnabled($0, source: "controlled_panel") }
        )
    }

    private var disclosureAnimation: Animation? {
        AstraMotion.disclosure(reduceMotion: reduceMotion)
    }

    private var hasDisplayablePage: Bool { session.hasDisplayablePage }
}

private struct ControlledStageState {
    let label: String
    let systemImage: String
    let tint: Color

    static func ready(_ label: String) -> ControlledStageState {
        ControlledStageState(label: label, systemImage: "checkmark.circle.fill", tint: Stanford.statusHealthy)
    }

    static func active(_ label: String) -> ControlledStageState {
        ControlledStageState(label: label, systemImage: "arrow.triangle.2.circlepath", tint: Stanford.statusInfo)
    }

    static func waiting(_ label: String) -> ControlledStageState {
        ControlledStageState(label: label, systemImage: "circle", tint: .secondary)
    }

    static func failed(_ label: String) -> ControlledStageState {
        ControlledStageState(label: label, systemImage: "exclamationmark.triangle.fill", tint: Stanford.statusError)
    }
}
