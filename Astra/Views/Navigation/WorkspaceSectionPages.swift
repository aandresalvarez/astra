import SwiftData
import SwiftUI
import ASTRAModels

/// The Capabilities, Folders, Apps or Routines page of a workspace.
///
/// Each page is its own view with its own state, so only the one on screen
/// loads anything. What they do comes from the workspace home
/// (`WorkspaceHomeView`, "Shared with the workspace pages"); only the look is
/// theirs.
struct WorkspaceSectionPage: View {
    let section: WorkspaceSection
    let workspace: Workspace
    let onNewApp: () -> Void
    let onConfigure: () -> Void
    var onManageCapabilities: (() -> Void)?
    var onOpenWorkspaceApp: ((WorkspaceApp) -> Void)?
    var onNewSchedule: (() -> Void)?
    var onEditSchedule: ((TaskSchedule) -> Void)?
    var onAddSSHConnection: (() -> Void)?
    var sshReloadTrigger: Int = 0
    /// Rows that the window already loads for the header's count. Without them
    /// the Capabilities page loads its own.
    var capabilityRows: WorkspaceShellCapabilityRows?

    var body: some View {
        // A deleted workspace re-runs this body before the parent unmounts it.
        if workspace.isLive {
            page
                // Another workspace starts clean: no open question about a
                // folder of the previous one, and none of its rows.
                .id(workspace.id)
                .background(Stanford.panelBackground)
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private var page: some View {
        switch section {
        case .capabilities:
            if let capabilityRows {
                WorkspaceCapabilitiesPage(workspace: workspace, rows: capabilityRows[workspace], onManage: manage)
            } else {
                WorkspaceCapabilitiesLoadingPage(workspace: workspace, onManage: manage)
            }
        case .folders:
            WorkspaceFoldersPage(
                workspace: workspace, serversReloadTrigger: sshReloadTrigger, onAddServer: onAddSSHConnection
            )
        case .apps:
            WorkspaceAppsQueryPage(workspace: workspace, onNewApp: onNewApp, onOpen: onOpenWorkspaceApp)
        case .routines:
            WorkspaceRoutinesPage(workspace: workspace, onNew: onNewSchedule, onEdit: onEditSchedule)
        case .overview, .tasks, .context:
            // These have views of their own.
            Color.clear
        }
    }

    private var manage: () -> Void { onManageCapabilities ?? onConfigure }
}

/// The words at the top of a page.
struct WorkspaceSectionPageCopy: Equatable {
    let title: String
    /// What the page holds, in one sentence.
    let detail: String
    /// Takes the place of `detail` while there is nothing to list. It says what
    /// the button does, never that something is missing: with no list below,
    /// this sentence and the button are the whole page.
    let emptyDetail: String
    let addTitle: String

    /// Nil for the sections that are not plain lists.
    init?(_ section: WorkspaceSection) {
        switch section {
        case .capabilities: self = .capabilities
        case .folders: self = .folders
        case .apps: self = .apps
        case .routines: self = .routines
        case .overview, .tasks, .context: return nil
        }
    }

    private init(title: String, detail: String, emptyDetail: String, addTitle: String) {
        self.title = title
        self.detail = detail
        self.emptyDetail = emptyDetail
        self.addTitle = addTitle
    }

    func detail(isEmpty: Bool) -> String { isEmpty ? emptyDetail : detail }

    static let capabilities = WorkspaceSectionPageCopy(
        title: "What ASTRA can use in this workspace",
        detail: "A capability is a skill, an account or a tool that the tasks here can use.",
        emptyDetail: "Add a skill, an account or a tool, and the tasks here can use it.",
        addTitle: "Add or manage"
    )
    static let folders = WorkspaceSectionPageCopy(
        title: "Where ASTRA can work",
        detail: "Tasks work in the main folder, and can also use the folders and servers you add.",
        emptyDetail: "Add a folder, and the tasks here can read files and run commands in it.",
        addTitle: WorkspaceFolderPresentation.addFolderActionTitle
    )
    static let apps = WorkspaceSectionPageCopy(
        title: "Small tools built for this workspace",
        detail: "Open an app to use it, or build another one with ASTRA.",
        emptyDetail: "Build a small tool for this workspace, or import one that someone shared with you.",
        addTitle: "New app"
    )
    static let routines = WorkspaceSectionPageCopy(
        title: "Work that repeats in this workspace",
        detail: "Routines run while ASTRA is open, and a late one starts when you open ASTRA.",
        emptyDetail: "Describe work that repeats, and ASTRA starts it on a schedule.",
        addTitle: "New routine"
    )

    static let serversTitle = "Remote servers"
    static let serversEmptyDetail = "Connect a server over SSH, and the tasks here can run commands on it."

    /// Plugins that are on but have no row: their package left the library, or
    /// a policy hides it. They count, so the page says where they are.
    static func unlistedCapabilities(_ count: Int, besideRows: Bool) -> String {
        let subject = besideRows
            ? "\(count) more \(count == 1 ? "is" : "are") on"
            : "\(count) \(count == 1 ? "capability is" : "capabilities are") on"
        return "\(subject) but not listed here. Choose \(capabilities.addTitle) to see \(count == 1 ? "it" : "them")."
    }
}

/// The numbers beside the sections in the header, from values the window has
/// already loaded: it reads no folder and runs no query.
struct WorkspaceSectionCounts: Equatable {
    /// Nil until the capability catalog is read, so the header never shows a
    /// number that changes a moment later.
    var capabilities: Int?
    var apps: Int
    var routines: Int

    init(capabilities: Int?, apps: Int, routines: Int) {
        self.capabilities = capabilities
        self.apps = apps
        self.routines = routines
    }

    /// `capabilityRows` is what `WorkspaceCapabilityRowsLoader` keeps.
    @MainActor
    init(workspace: Workspace, apps: Int, capabilityRows: [WorkspaceHomeCapabilityRow]?) {
        self.init(
            capabilities: capabilityRows.map {
                $0.count + WorkspaceHomeCapabilityRow.unlistedEnabledCount(in: workspace, rows: $0)
            },
            apps: apps,
            routines: workspace.schedules.count
        )
    }

    /// By section, as the header takes them. A number that is not known is left
    /// out; the header itself hides a zero.
    var bySection: [WorkspaceSection: Int] {
        var counts: [WorkspaceSection: Int] = [.apps: apps, .routines: routines]
        counts[.capabilities] = capabilities
        return counts
    }
}

// MARK: - Page parts

/// The one button that adds something to a page.
struct WorkspaceSectionAddButton: View {
    let title: String
    var symbolName: String? = "plus"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if let symbolName {
                Label(title, systemImage: symbolName)
            } else {
                Text(title)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .fixedSize()
    }
}

/// One line of a page's card: 56 pt with a description, 44 pt without.
struct WorkspaceSectionRow<Trailing: View>: View {
    static var iconWidth: CGFloat { 20 }
    static var iconSpacing: CGFloat { 12 }

    let isFirst: Bool
    let symbolName: String
    let title: String
    var detail = ""
    var detailIsPath = false
    /// For something that is off: it stays in the list, one step quieter.
    var isDimmed = false
    var onOpen: (() -> Void)?
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        VStack(spacing: 0) {
            if !isFirst {
                Divider().padding(.leading, Self.iconWidth + Self.iconSpacing)
            }
            HStack(spacing: Self.iconSpacing) {
                if let onOpen {
                    Button(action: onOpen) { summary.contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                } else {
                    summary
                }
                trailing()
                if let onOpen {
                    // The same action as the row, for a pointer that aims at the
                    // arrow. Keyboard and VoiceOver already have the row.
                    Button(action: onOpen) {
                        Image(systemName: "chevron.right")
                            .font(Stanford.ui(11, weight: .semibold))
                            .foregroundStyle(Stanford.textTertiary)
                            .frame(minHeight: height)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .accessibilityHidden(true)
                }
            }
        }
    }

    private var height: CGFloat {
        detail.isEmpty ? WorkspacePageLayout.rowHeight : WorkspacePageLayout.rowHeightWithDetail
    }

    private var summary: some View {
        HStack(spacing: Self.iconSpacing) {
            Image(systemName: symbolName)
                .font(Stanford.ui(14))
                .foregroundStyle(isDimmed ? Stanford.textTertiary : Stanford.textSecondary)
                .frame(width: Self.iconWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(Stanford.ui(15, weight: .semibold))
                    .foregroundStyle(isDimmed ? Stanford.textSecondary : Stanford.black)
                    .lineLimit(1)
                if !detail.isEmpty {
                    Text(detail)
                        .font(detailIsPath ? Stanford.mono(12) : Stanford.ui(13))
                        .foregroundStyle(isDimmed ? Stanford.textTertiary : Stanford.textSecondary)
                        .lineLimit(1)
                        .truncationMode(detailIsPath ? .middle : .tail)
                        .help(detail)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: height)
        .accessibilityElement(children: .combine)
    }
}

extension WorkspaceSectionRow where Trailing == EmptyView {
    init(
        isFirst: Bool, symbolName: String, title: String, detail: String = "",
        detailIsPath: Bool = false, onOpen: (() -> Void)? = nil
    ) {
        self.init(
            isFirst: isFirst, symbolName: symbolName, title: title, detail: detail,
            detailIsPath: detailIsPath, onOpen: onOpen, trailing: { EmptyView() }
        )
    }
}

/// A small action on the right of a row, with its name in the tooltip.
struct WorkspaceSectionRowButton: View {
    let symbolName: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbolName)
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.textSecondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}
