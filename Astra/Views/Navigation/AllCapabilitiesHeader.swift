import SwiftUI
import ASTRAModels

/// The row at the top of "All capabilities" and of the pages behind it. It
/// takes the place of the workspace header: the same height, color and drag
/// area.
struct AllCapabilitiesHeader: View, Equatable {
    let state: CapabilityPagesState
    let directory: CapabilityDirectory
    /// Whether there is a workspace to add a capability for.
    let canAdd: Bool
    /// Goes back to the workspace the person came from, with this row open.
    let onBack: (UUID, String?) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state === rhs.state && lhs.directory === rhs.directory && lhs.canAdd == rhs.canAdd
    }

    var body: some View {
        let crumbs = AllCapabilitiesCrumb.crumbs(
            for: state.route,
            capability: { directory.entry($0)?.name },
            connection: { directory.connection($0)?.name },
            file: state.file?.name
        )
        HStack(spacing: 12) {
            if crumbs.count > 1 {
                path(crumbs)
            } else {
                Text(AllCapabilitiesCrumb.rootTitle)
                    .font(Stanford.heading(18))
                    .foregroundStyle(Stanford.black)
                    .fixedSize()
                    .allowsHitTesting(false)
                    .accessibilityAddTraits(.isHeader)
            }
            if let origin = state.origin {
                WorkspacePageVerb("Back to \(origin.name)") { onBack(origin.id, state.route.openedInWorkspace) }
                    .lineLimit(1)
                    .help("Open the capabilities of \(origin.name)")
            }
            Spacer(minLength: 8)
            if state.route == .list {
                AllCapabilitiesFindField(state: state)
                AllCapabilitiesAddMenu(canAdd: canAdd, onChoose: state.add)
            }
            WorkspaceShellTrailingSlot()
        }
        // The title starts where the tile of a workspace does.
        .padding(.leading, 24)
        .padding(.trailing, 14)
        .frame(height: WorkspacePageLayout.headerHeight)
        .background { WorkspaceShellDragArea() }
        .background(Stanford.cardBackground, ignoresSafeAreaEdges: .top)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Stanford.separator).frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("All capabilities header")
    }

    private func path(_ crumbs: [AllCapabilitiesCrumb]) -> some View {
        HStack(spacing: 8) {
            ForEach(crumbs) { crumb in
                if let route = crumb.route {
                    Button(crumb.title) { state.show(route) }
                        .buttonStyle(.plain)
                        .foregroundStyle(Stanford.textSecondary)
                        .help(crumb.id == 0 ? "See every capability" : "See \(crumb.title)")
                        .modifier(BackShortcut(isOn: crumb.id == crumbs.count - 2))
                        // The names that lead back stay whole; the last one gives way.
                        .layoutPriority(1)
                    Text("/").foregroundStyle(Stanford.textTertiary).accessibilityHidden(true)
                } else {
                    Text(crumb.title)
                        .fontWeight(.semibold)
                        .foregroundStyle(Stanford.black)
                        .truncationMode(.middle)
                        .help(crumb.title)
                        .accessibilityAddTraits(.isHeader)
                }
            }
        }
        .font(Stanford.ui(14))
        .lineLimit(1)
    }
}

/// ⌘[ goes to the page before, as in Finder.
private struct BackShortcut: ViewModifier {
    let isOn: Bool

    func body(content: Content) -> some View {
        content.keyboardShortcut(isOn ? KeyboardShortcut("[", modifiers: .command) : nil)
    }
}

/// A name in the row, from "All capabilities" to the open page.
struct AllCapabilitiesCrumb: Equatable, Identifiable {
    static let rootTitle = "All capabilities"

    let id: Int
    let title: String
    /// Where it leads. Nil for the open page.
    let route: CapabilityRoute?

    static func crumbs(
        for route: CapabilityRoute, capability: (String) -> String?, connection: (UUID) -> String?, file: String? = nil
    ) -> [AllCapabilitiesCrumb] {
        var routes: [CapabilityRoute] = []
        var next: CapabilityRoute? = route
        while let current = next {
            routes.insert(current, at: 0)
            next = current.parent
        }
        return routes.enumerated().map { index, step in
            let title = switch step {
            case .list: rootTitle
            case .capability(let id): capability(id) ?? "Capability"
            case .connection(let id, of: _): connection(id) ?? "Connection"
            case .newConnection: "New connection"
            case .new: CapabilityNewWords.newTitle
            case .edit: "Edit"
            case .file: file ?? "File"
            }
            return AllCapabilitiesCrumb(id: index, title: title, route: step == route ? nil : step)
        }
    }
}

/// Finds a capability by its name, what it does, or one of its connections.
/// Escape empties it, and the down arrow goes to the list.
private struct AllCapabilitiesFindField: View {
    @Bindable var state: CapabilityPagesState
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(Stanford.textSecondary)
            TextField("Find a capability", text: $state.text)
                .textFieldStyle(.plain)
                .focused($isFocused)
                .onKeyPress(.escape) {
                    guard !state.text.isEmpty, !CapabilityInput.isComposing else { return .ignored }
                    state.text = ""
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    guard !CapabilityInput.isComposing else { return .ignored }
                    state.focusList()
                    return .handled
                }
                .accessibilityLabel("Find a capability")
                .accessibilityIdentifier("AllCapabilitiesFind")
            if !state.text.isEmpty {
                Button { state.text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Stanford.textSecondary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Clear")
                .accessibilityLabel("Clear")
            }
        }
        .font(Stanford.ui(13))
        .padding(.horizontal, 10)
        .frame(minWidth: 120, idealWidth: 220, maxWidth: 220)
        .frame(height: 30)
        .contentShape(Rectangle())
        .onTapGesture { isFocused = true }
        .overlay {
            RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                .strokeBorder(
                    isFocused ? Stanford.focusRing : Color.primary.opacity(Stanford.strokeActive),
                    lineWidth: isFocused ? Stanford.strokeFocusWidth : 1
                )
        }
    }
}

/// The ways to get a capability that is not in the list. The first two are
/// pages, a file is chosen in a panel of the system, and the sources are one of
/// today's panels.
enum AllCapabilitiesAddition: String, Identifiable, CaseIterable, Sendable {
    case create, server, file, source

    var id: String { rawValue }

    var title: String {
        switch self {
        case .create: "Create one…"
        case .server: "From an MCP server…"
        case .file: "From a file…"
        case .source: "From a source…"
        }
    }
}

private struct AllCapabilitiesAddMenu: View {
    let canAdd: Bool
    let onChoose: (AllCapabilitiesAddition) -> Void

    var body: some View {
        Menu("Add") {
            Button(AllCapabilitiesAddition.create.title) { onChoose(.create) }
            Button(AllCapabilitiesAddition.server.title) { onChoose(.server) }
            Button(AllCapabilitiesAddition.file.title) { onChoose(.file) }
            Divider()
            Button(AllCapabilitiesAddition.source.title) { onChoose(.source) }
        }
        .fixedSize()
        .disabled(!canAdd)
        .help(canAdd ? "Create a capability, or bring one in" : "Add a workspace first")
    }
}
