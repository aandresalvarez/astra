import SwiftUI
import ASTRACore

/// The foot of the bar: the app menu, and the update when there is one. It has
/// the entries of `AppAccessMenu`. That view cannot stand on a bar that is dark
/// in both modes: it reads the scheme it stands in to offer the other one, and
/// its drawer is as wide as the bar.
struct WorkspaceBarFooter: View {
    @ObservedObject var appUpdateController: AppUpdateController
    var isNarrow = false
    var onShowConfigure: (() -> Void)?

    @Environment(\.workspaceBarContentScheme) private var contentScheme
    @State private var isMenuShown = false
    @State private var isHovered = false

    var body: some View {
        Group {
            if isNarrow {
                VStack(spacing: 6) {
                    updateButton
                    menuButton
                }
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
            } else {
                HStack(spacing: 8) {
                    menuButton
                    updateButton
                        .padding(.trailing, WorkspaceBarLayout.rowTrailingPadding)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("AppAccessSidebarFooter")
    }

    private var menuButton: some View {
        Button { isMenuShown.toggle() } label: {
            menuLabel.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(isHovered || isMenuShown ? Stanford.workspaceBarHover : .clear)
        .onHover { isHovered = $0 }
        .help("Settings, logs, usage and updates")
        .accessibilityIdentifier("AppAccessMenuButton")
        .accessibilityLabel("ASTRA app menu")
        .popover(isPresented: $isMenuShown, arrowEdge: isNarrow ? .trailing : .top) {
            WorkspaceBarAppMenu(
                appUpdateController: appUpdateController,
                contentScheme: contentScheme,
                onShowConfigure: onShowConfigure,
                dismiss: { isMenuShown = false }
            )
            // A popover is a window of its own with the background of the app.
            .environment(\.colorScheme, contentScheme)
        }
    }

    @ViewBuilder
    private var menuLabel: some View {
        if isNarrow {
            WorkspaceBarIcon(symbolName: AppAccessMenuPresentation.footerIconSystemName)
        } else {
            HStack(spacing: 8) {
                Image(systemName: AppAccessMenuPresentation.footerIconSystemName)
                    .font(Stanford.ui(14, weight: .medium))
                    .frame(width: 22)
                Text(AppAccessMenuPresentation.footerMenuTitle)
                    .font(Stanford.ui(13, weight: .semibold))
                Spacer(minLength: 0)
                Image(systemName: "chevron.up")
                    .font(Stanford.ui(10, weight: .semibold))
                    .foregroundStyle(Stanford.textSecondary)
            }
            .foregroundStyle(Stanford.readingText)
            .padding(.leading, WorkspaceBarLayout.leadingInset + WorkspaceBarLayout.rowLeadingPadding)
            .padding(.trailing, WorkspaceBarLayout.rowTrailingPadding)
            .frame(maxWidth: .infinity)
            .frame(height: WorkspacePageLayout.rowHeight)
        }
    }

    @ViewBuilder
    private var updateButton: some View {
        if appUpdateController.shouldShowUpdateButton {
            Button(action: appUpdateController.checkForUpdatesFromButton) {
                Image(systemName: "arrow.down.to.line")
                    .font(Stanford.ui(13, weight: .semibold))
                    .foregroundStyle(Stanford.workspaceTileText)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Stanford.interactive))
            }
            .buttonStyle(.plain)
            .help(appUpdateController.statusMessage ?? "Install the available ASTRA update")
            .accessibilityIdentifier("AppAccessAvailableUpdateButton")
            .accessibilityLabel(appUpdateController.buttonTitle)
        }
    }
}

/// The entries of the app menu, in the scheme of the content.
struct WorkspaceBarAppMenu: View {
    @ObservedObject var appUpdateController: AppUpdateController
    let contentScheme: ColorScheme
    var onShowConfigure: (() -> Void)?
    let dismiss: () -> Void

    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var appSettings: AppSettingsSnapshotStore

    var body: some View {
        VStack(alignment: .leading, spacing: AppAccessMenuPresentation.drawerRowSpacing) {
            ForEach(AppAccessDestination.allCases) { destination in
                row(destination.title, symbolName: destination.systemImageName, help: destination.helpText) {
                    open(destination)
                }
                .accessibilityIdentifier("AppAccessMenuItem.\(destination.rawValue)")
            }
            if let onShowConfigure {
                row("Configure…", symbolName: "slider.horizontal.3", help: "Manage capabilities") {
                    dismiss()
                    onShowConfigure()
                }
            }
            updateRow
            row(appearance.title, symbolName: appearance.systemImageName, help: appearance.helpText) {
                dismiss()
                appSettings.setAppearance(appearance.target)
            }
            .accessibilityIdentifier("AppAccessMenuItem.appearanceToggle")
        }
        .padding(AppAccessMenuPresentation.drawerPadding)
        .frame(width: 260)
    }

    private var appearance: AppearanceTogglePresentation {
        AppearanceTogglePresentation.make(currentColorScheme: contentScheme)
    }

    /// Stays open, so the person sees what the check finds. While a check is
    /// not possible the row says why instead of fading out.
    private var updateRow: some View {
        let update = AppAccessUpdateCheckPresentation.make(
            status: appUpdateController.status,
            canCheckForUpdates: appUpdateController.canCheckForUpdates,
            appDisplayName: AppChannel.current.displayName
        )
        return row(
            update.title,
            detail: update.detail,
            symbolName: update.systemImageName,
            isBusy: update.showsProgress,
            help: update.detail,
            action: update.isEnabled ? { appUpdateController.checkForUpdates() } : nil
        )
        .accessibilityIdentifier("AppAccessMenuItem.checkForUpdates")
    }

    private func row(
        _ title: String,
        detail: String? = nil,
        symbolName: String,
        isBusy: Bool = false,
        help: String,
        action: (() -> Void)?
    ) -> some View {
        WorkspaceBarAppMenuRow(title: title, detail: detail, symbolName: symbolName, isBusy: isBusy, action: action)
            .help(help)
    }

    private func open(_ destination: AppAccessDestination) {
        dismiss()
        switch destination {
        case .settings: openSettings()
        case .logs: openWindow(id: AppWindowIDs.logs)
        case .usage: openWindow(id: AppWindowIDs.usage)
        }
    }
}

private struct WorkspaceBarAppMenuRow: View {
    let title: String
    let detail: String?
    let symbolName: String
    let isBusy: Bool
    /// Nil makes the row a line of text.
    let action: (() -> Void)?

    @State private var isHovered = false

    var body: some View {
        if let action {
            Button(action: action) { label }
                .buttonStyle(.plain)
                .background(
                    Color.primary.opacity(isHovered ? Stanford.fillSoft : 0),
                    in: RoundedRectangle(cornerRadius: Stanford.radiusSmall, style: .continuous)
                )
                .onHover { isHovered = $0 }
                .accessibilityLabel(title)
                .accessibilityValue(detail ?? "")
        } else {
            label.accessibilityElement(children: .combine)
        }
    }

    private var label: some View {
        HStack(spacing: 9) {
            ZStack {
                if isBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: symbolName)
                        .font(Stanford.ui(13, weight: .medium))
                        .foregroundStyle(Stanford.textSecondary)
                }
            }
            .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Stanford.ui(13, weight: .medium)).foregroundStyle(.primary)
                if let detail {
                    Text(detail).font(Stanford.caption(11)).foregroundStyle(Stanford.textSecondary).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: detail == nil
            ? AppAccessMenuPresentation.drawerRowHeight
            : AppAccessMenuPresentation.updateCheckRowHeight)
        .contentShape(Rectangle())
    }
}
