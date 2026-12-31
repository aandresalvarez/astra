import SwiftData
import SwiftUI
import ASTRAModels

/// The Capabilities, Apps or Routines page of a workspace.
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
    /// Which page of its routines the workspace shows, and what the pages ask
    /// of the window.
    let routines: RoutinePagesState
    var routineActions = RoutinePageActions()
    /// Rows that the window already loads for the header's count. Without them
    /// the Capabilities page loads its own.
    var capabilityRows: WorkspaceShellCapabilityRows?
    /// Where the Capabilities page leads. Without them everything opens the
    /// window for capabilities.
    var capabilityRoutes: WorkspaceCapabilityRoutes?
    /// The row of the Capabilities page that is unfolded when it appears: a
    /// connection's UUID, or the ID of a package.
    var openedCapability: String?

    var body: some View {
        // A deleted workspace re-runs this body before the parent unmounts it.
        if workspace.isLive {
            page
                // Another workspace starts clean, with none of the rows of the
                // previous one.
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
            let routes = capabilityRoutes ?? .onlyManage(onManageCapabilities ?? onConfigure)
            if let capabilityRows {
                WorkspaceCapabilityPage(
                    workspace: workspace, rows: capabilityRows, routes: routes, opened: openedCapability
                )
            } else {
                WorkspaceCapabilityLoadingPage(workspace: workspace, routes: routes, opened: openedCapability)
            }
        case .apps:
            WorkspaceAppsQueryPage(workspace: workspace, onNewApp: onNewApp, onOpen: onOpenWorkspaceApp)
        case .routines:
            RoutinePages(
                workspace: workspace, state: routines, capabilityRows: capabilityRows, actions: routineActions
            )
        case .overview, .tasks, .files, .context:
            // These have views of their own.
            Color.clear
        }
    }
}

/// The words at the top of a page.
struct WorkspaceSectionPageCopy: Equatable {
    let title: String
    /// What the page holds, in one sentence. Routines have two: when they run,
    /// and what happens to a late one.
    let detail: String
    /// Takes the place of `detail` while there is nothing to list. It says what
    /// the button does, never that something is missing: with no list below,
    /// this sentence and the button are the whole page.
    let emptyDetail: String
    /// The same two in an archived workspace, where the page adds nothing and
    /// turns nothing on.
    let archivedDetail: String
    let archivedEmptyDetail: String
    let addTitle: String

    /// Nil for the sections that are not plain lists.
    init?(_ section: WorkspaceSection) {
        switch section {
        case .capabilities: self = .capabilities
        case .apps: self = .apps
        case .routines: self = .routines
        case .overview, .tasks, .files, .context: return nil
        }
    }

    private init(
        title: String, detail: String, emptyDetail: String,
        archivedDetail: String, archivedEmptyDetail: String, addTitle: String
    ) {
        self.title = title
        self.detail = detail
        self.emptyDetail = emptyDetail
        self.archivedDetail = archivedDetail
        self.archivedEmptyDetail = archivedEmptyDetail
        self.addTitle = addTitle
    }

    func detail(isEmpty: Bool, isArchived: Bool = false) -> String {
        if isArchived { return isEmpty ? archivedEmptyDetail : archivedDetail }
        return isEmpty ? emptyDetail : detail
    }

    static let capabilities = WorkspaceSectionPageCopy(
        title: "What ASTRA can use in this workspace",
        detail: "Turn on what the tasks here can use.",
        emptyDetail: "Add a skill, an account or a tool, and the tasks here can use it.",
        archivedDetail: "What the tasks here can use again after you restore the workspace.",
        archivedEmptyDetail: "This workspace has no capabilities.",
        addTitle: "Add capability"
    )
    static let apps = WorkspaceSectionPageCopy(
        title: "Small tools built for this workspace",
        detail: "Open an app to use it, or build another one with ASTRA.",
        emptyDetail: "Build a small tool for this workspace, or import one that someone shared with you.",
        archivedDetail: "You can open them and read what they show.",
        archivedEmptyDetail: "This workspace has no apps.",
        addTitle: "New app"
    )
    static let routines = WorkspaceSectionPageCopy(
        title: "Work that repeats in this workspace",
        detail: routinesRun,
        // The examples below say what one can do.
        emptyDetail: routinesRun,
        archivedDetail: "Stopped, because this workspace is archived.",
        archivedEmptyDetail: "This workspace has no routines.",
        addTitle: RoutinePageText.newTitle
    )
    private static let routinesRun =
        "Routines run while ASTRA is open. A routine that is late runs when you open ASTRA."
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

    /// `capabilityRows` is what `WorkspaceShellCapabilityRows` keeps.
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
