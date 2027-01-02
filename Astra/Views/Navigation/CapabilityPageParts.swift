import SwiftUI

/// The column of a page behind the list. It says whether there is room for a
/// second column, before the first frame.
struct CapabilityPageScroll<Content: View>: View {
    /// The main column keeps 560 pt beside the facts.
    static var wideWidth: CGFloat { 560 + 36 + 180 + 2 * WorkspacePageLayout.horizontalPadding }

    @ViewBuilder let content: (_ isWide: Bool) -> Content

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 28) { content(geometry.size.width >= Self.wideWidth) }
                    .frame(maxWidth: WorkspacePageLayout.columnWidth, alignment: .leading)
                    .padding(.horizontal, WorkspacePageLayout.horizontalPadding)
                    .padding(.vertical, WorkspacePageLayout.verticalPadding)
                    .frame(maxWidth: .infinity)
            }
        }
    }
}

/// The logo, the name, and what can be done with the whole of it.
struct CapabilityPageTitle<Trailing: View>: View {
    private let mark: CapabilityMark
    private let size: CGFloat
    private let title: String
    private let detail: String
    private let trailing: Trailing

    @Environment(\.capabilityPageDone) private var done

    init(
        mark: CapabilityMark, size: CGFloat, title: String, detail: String, @ViewBuilder trailing: () -> Trailing
    ) {
        self.mark = mark
        self.size = size
        self.title = title
        self.detail = detail
        self.trailing = trailing()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            titleRow
            if let done { CapabilityDoneNote(text: done) }
        }
    }

    private var titleRow: some View {
        HStack(spacing: 16) {
            CapabilityLogoTile(mark, size: size)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Stanford.pageTitle(24))
                    .foregroundStyle(Stanford.black)
                    .accessibilityAddTraits(.isHeader)
                Text(detail).font(Stanford.ui(15)).foregroundStyle(Stanford.textSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            HStack(spacing: 12) { trailing }
        }
    }
}

/// What the person just did, under the title of the page it led to. The next
/// move takes it away.
private struct CapabilityDoneNote: View {
    let text: String

    var body: some View {
        CapabilityNewNote(text, mark: .good).onAppear { AccessibilityNotification.Announcement(text).post() }
    }
}

private struct CapabilityPageDoneKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    /// For the title of the open page.
    var capabilityPageDone: String? {
        get { self[CapabilityPageDoneKey.self] }
        set { self[CapabilityPageDoneKey.self] = newValue }
    }
}

/// The text that tasks read, for a person to read too.
struct CapabilityInstructionsPart: View {
    let text: String
    let detail: String

    var body: some View {
        CapabilityPart("What tasks should know", detail: detail) {
            ScrollView { CapabilityInstructionsText(text: text).padding(.vertical, 14) }
                .frame(maxHeight: 320)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct CapabilityInstructionsText: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Stanford.ui(15))
            .lineSpacing(3)
            .foregroundStyle(Stanford.black)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Where it is on, and the way to turn it on in one more. A row opens that
/// workspace, which has the switch. An archived one is in the list, because it
/// loses this too when it is removed, and is not counted.
struct CapabilityWorkspacesPart: View {
    /// Above this the card starts with four, and says how many there are.
    static let maximumShown = 5
    static let shownOfMany = 4

    let workspaces: [CapabilityWorkspaceRef]
    /// What a workspace changes for itself, by its ID.
    var values: [UUID: String] = [:]
    /// The row that the page of the workspace opens.
    let opened: String
    let choices: [CapabilityWorkspaceRef]
    let turnOn: (UUID) -> Void
    let open: (UUID, String?) -> Void

    @State private var showsAll = false

    static func shown(_ count: Int, showsAll: Bool) -> Int {
        showsAll || count <= maximumShown ? count : shownOfMany
    }

    static func detail(_ workspaces: [CapabilityWorkspaceRef]) -> String {
        let inUse = workspaces.count { !$0.isArchived }
        if inUse > 0 { return "On in \(inUse)" }
        return workspaces.isEmpty ? "Off in all of them" : AllCapabilitiesContent.onlyArchived
    }

    var body: some View {
        let on = Set(workspaces.map(\.id))
        let shown = Self.shown(workspaces.count, showsAll: showsAll)
        CapabilityPart("Workspaces", detail: Self.detail(workspaces)) {
            CapabilityTurnOnMenu(workspaces: choices.filter { !on.contains($0.id) }, onChoose: turnOn) {
                MenuFieldLabel("Turn on in…", size: 13, symbolName: "chevron.down")
            }
            .menuFieldStyle()
            .frame(height: 24)
        } content: {
            if workspaces.isEmpty {
                Text("No workspace uses it yet.")
                    .font(Stanford.ui(15))
                    .foregroundStyle(Stanford.textSecondary)
                    .frame(height: 46)
            }
            ForEach(workspaces.prefix(shown)) { workspace in
                if workspace.id != workspaces.first?.id { Divider() }
                Button { open(workspace.id, opened) } label: {
                    HStack(spacing: 10) {
                        WorkspaceTile(look: workspace.tile, size: 20)
                        Text(workspace.name)
                            .font(Stanford.ui(15))
                            .foregroundStyle(Stanford.black)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if workspace.isArchived { WorkspaceArchivedMark() }
                        Spacer(minLength: 12)
                        if let value = values[workspace.id] {
                            Text(value).font(Stanford.ui(13)).foregroundStyle(Stanford.textSecondary).lineLimit(1)
                        }
                        CapabilityChevron()
                    }
                    .frame(height: WorkspacePageLayout.rowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open the capabilities of \(workspace.name)")
            }
            if shown < workspaces.count {
                Divider()
                Button { showsAll = true } label: {
                    Text("Show all \(workspaces.count)")
                        .font(Stanford.ui(13, weight: .semibold))
                        .foregroundStyle(Stanford.workspaceAccent)
                        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// What failed, above the page, and under it each earlier change that is not
/// finished. That one stays until it is: it blocks others, also after the
/// message is gone and on every page.
struct CapabilityFailureBanner: View {
    let state: CapabilityPagesState
    @State private var unfinished = PluginStateRecoveryList(isForPages: true)

    private var isShown: Bool { state.failure != nil || !unfinished.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let failure = state.failure {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(Stanford.statusError)
                        .accessibilityHidden(true)
                    CapabilityErrorText(failure.message)
                    Spacer(minLength: 8)
                    Button { state.failure = nil } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Stanford.textSecondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Hide this message")
                    .accessibilityLabel("Hide this message")
                }
            }
            PluginStateRecoverySection(
                list: unfinished, onChanged: { state.failure = nil },
                onError: { state.failure = CapabilityFailure(message: $0) }
            )
        }
        .padding(.horizontal, WorkspacePageLayout.horizontalPadding)
        .padding(.vertical, isShown ? 8 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Stanford.statusError.opacity(isShown ? Stanford.fillSoft : 0))
        .overlay(alignment: .bottom) {
            if isShown { Rectangle().fill(Stanford.separator).frame(height: 1) }
        }
        .onChange(of: state.failure, initial: true) {
            guard state.failure != nil else { return }
            state.failureAppeared()
            unfinished.refresh()
        }
    }
}
