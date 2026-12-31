import AppKit
import SwiftUI
import ASTRAModels

/// What the person set on the All tasks page. The row at the top of the window
/// and the list under it both read it, so the window owns it.
@MainActor
@Observable
final class AllTasksPageState {
    var text = ""
    var isOlderOpen = false
    /// Goes up each time the person asks for the page, also while it is open:
    /// the list goes back to its start.
    private(set) var visit = 0
    /// Goes up when the keyboard leaves the field for the list.
    private(set) var listFocusRequest = 0

    func open() {
        text = ""
        isOlderOpen = false
        visit += 1
    }

    func focusList() { listFocusRequest += 1 }
}

/// The row at the top of the All tasks page. It takes the place of the
/// workspace header: the same height, color and drag area.
struct AllTasksHeader: View, Equatable {
    let state: AllTasksPageState
    /// The ones that are not deleted, in any order.
    let workspaces: [Workspace]
    /// The order of the bar. Read when the list opens.
    var ordered: ([Workspace]) -> [Workspace] = { WorkspaceBarPreferences().ordered($0) }
    let onNewTask: (Workspace) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state === rhs.state && lhs.workspaces.elementsEqual(rhs.workspaces, by: ===)
    }

    var body: some View {
        HStack(spacing: 12) {
            Text("All tasks")
                .font(Stanford.heading(18))
                .foregroundStyle(Stanford.black)
                .fixedSize()
                .allowsHitTesting(false)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            AllTasksFindField(state: state)
            // A task always belongs to a workspace.
            if workspaces.contains(where: \.isInUse) {
                AllTasksNewTaskButton(choices: choices, onChoose: startTask)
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
        .accessibilityLabel("All tasks header")
    }

    private func choices() -> [AllTasksWorkspaceChoice] {
        AllTasksWorkspaceChoice.choices(for: workspaces, ordered: ordered)
    }

    private func startTask(in workspaceID: UUID) {
        guard let workspace = workspaces.first(where: { $0.isInUse && $0.id == workspaceID }) else { return }
        onNewTask(workspace)
    }
}

/// Finds tasks by their name or their workspace. Escape empties it, and the
/// down arrow goes to the list.
private struct AllTasksFindField: View {
    @Bindable var state: AllTasksPageState
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(Stanford.textSecondary)
            TextField("Find a task", text: $state.text)
                .textFieldStyle(.plain)
                .focused($isFocused)
                .onKeyPress(.escape) {
                    guard !state.text.isEmpty, !isComposing else { return .ignored }
                    state.text = ""
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    guard !isComposing else { return .ignored }
                    state.focusList()
                    return .handled
                }
                .accessibilityLabel("Find a task in every workspace")
                .accessibilityIdentifier("AllTasksFind")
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

    /// While an input method composes, the arrows and Escape belong to it.
    private var isComposing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
    }
}

// MARK: - New task

/// A workspace in the list "New task in".
struct AllTasksWorkspaceChoice: Equatable, Identifiable {
    let id: UUID
    let name: String
    let tile: WorkspaceTileLook

    /// The ones in use: nothing starts in an archived workspace.
    @MainActor
    static func choices(
        for workspaces: [Workspace], ordered: ([Workspace]) -> [Workspace]
    ) -> [AllTasksWorkspaceChoice] {
        ordered(workspaces.filter(\.isInUse)).map {
            AllTasksWorkspaceChoice(id: $0.id, name: $0.name, tile: WorkspaceTileLook($0))
        }
    }
}

/// Asks which workspace the task belongs to, and then opens its composer.
private struct AllTasksNewTaskButton: View {
    let choices: () -> [AllTasksWorkspaceChoice]
    let onChoose: (UUID) -> Void

    @State private var isOpen = false
    /// Made on the click that opens the list. It stays after that: the popover
    /// still draws it while it closes.
    @State private var list: [AllTasksWorkspaceChoice] = []
    @State private var clicks = AllTasksPopoverClicks()

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: "square.and.pencil").font(Stanford.ui(13, weight: .medium))
                Text("New task").font(Stanford.ui(13, weight: .semibold))
                Image(systemName: "chevron.down").font(Stanford.ui(10, weight: .bold))
            }
            .foregroundStyle(Stanford.workspaceTileText)
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(
                Stanford.interactive,
                in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(AllTasksPopoverButtonStyle(clicks: clicks))
        .fixedSize()
        .keyboardShortcut("n", modifiers: .command)
        .help("Choose the workspace of the new task (⌘N)")
        .accessibilityLabel("New task")
        .accessibilityHint("Opens a list of workspaces")
        .popover(isPresented: isPresented, arrowEdge: .bottom) {
            AllTasksWorkspaceList(
                choices: list,
                onChoose: { id in
                    isOpen = false
                    onChoose(id)
                },
                onClose: { isOpen = false }
            )
        }
    }

    private func toggle() {
        guard !clicks.hasJustClosed() else { return }
        if !isOpen { list = choices() }
        isOpen.toggle()
    }

    private var isPresented: Binding<Bool> {
        Binding(
            get: { isOpen },
            set: { isPresented in
                guard !isPresented, isOpen else { return }
                clicks.closed()
                isOpen = false
            }
        )
    }
}

/// Tells a click that opens the list from one that has just closed it. AppKit
/// closes a popover when the mouse goes down outside it, also on its own
/// button; the same click ends there and would open it again.
@MainActor
private final class AllTasksPopoverClicks {
    private var pressedAt: TimeInterval = 0
    private var closedAt: TimeInterval?

    func pressed() { pressedAt = NSApp.currentEvent?.timestamp ?? ProcessInfo.processInfo.systemUptime }
    func closed() { closedAt = ProcessInfo.processInfo.systemUptime }

    /// It answers once. The shortcut presses nothing, so it always opens.
    func hasJustClosed() -> Bool {
        defer { closedAt = nil }
        guard let closedAt, NSApp.currentEvent?.type == .leftMouseUp else { return false }
        return closedAt >= pressedAt
    }
}

private struct AllTasksPopoverButtonStyle: ButtonStyle {
    let clicks: AllTasksPopoverClicks

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.8 : 1)
            .onChange(of: configuration.isPressed) {
                if configuration.isPressed { clicks.pressed() }
            }
    }
}

/// The workspaces, starred ones first. Arrows move, Return opens, Escape and a
/// click outside close it.
struct AllTasksWorkspaceList: View {
    static let rowHeight: CGFloat = 36
    /// Ten rows; the rest scrolls.
    static let maximumListHeight: CGFloat = 360

    let choices: [AllTasksWorkspaceChoice]
    let onChoose: (UUID) -> Void
    let onClose: () -> Void
    @State private var selection: UUID?
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("New task in")
                .font(Stanford.ui(12, weight: .semibold))
                .foregroundStyle(Stanford.textSecondary)
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(choices) { choice in
                            AllTasksWorkspaceListRow(choice: choice, isSelected: choice.id == current) {
                                onChoose(choice.id)
                            }
                            .id(choice.id)
                        }
                    }
                }
                .frame(height: min(CGFloat(choices.count) * Self.rowHeight, Self.maximumListHeight))
                .onChange(of: selection) { if let selection { proxy.scrollTo(selection) } }
            }
        }
        .padding(6)
        .frame(width: 300)
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(.downArrow) { move(by: 1) }
        .onKeyPress(.upArrow) { move(by: -1) }
        .onKeyPress(.return) {
            guard let current else { return .ignored }
            onChoose(current)
            return .handled
        }
        .onKeyPress(.escape) {
            onClose()
            return .handled
        }
        .onAppear { isFocused = true }
        .task {
            // There is no text field to take the keyboard, and a request made
            // before the popover's window is ready is dropped.
            try? await Task.sleep(for: .milliseconds(60))
            isFocused = true
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("New task in")
    }

    private var current: UUID? { selection ?? choices.first?.id }

    private func move(by offset: Int) -> KeyPress.Result {
        selection = Self.moved(from: current, by: offset, in: choices)
        return .handled
    }

    /// It stops at both ends.
    static func moved(from id: UUID?, by offset: Int, in choices: [AllTasksWorkspaceChoice]) -> UUID? {
        guard let last = choices.indices.last else { return nil }
        guard let index = choices.firstIndex(where: { $0.id == id }) else { return choices[0].id }
        return choices[min(max(index + offset, 0), last)].id
    }
}

private struct AllTasksWorkspaceListRow: View {
    let choice: AllTasksWorkspaceChoice
    /// The row Return opens. The pointer has its own, lighter mark: the list
    /// scrolls under a pointer that rests on it, and the arrows must win.
    let isSelected: Bool
    let open: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                WorkspaceTile(look: choice.tile)
                Text(choice.name)
                    .font(Stanford.ui(14))
                    .foregroundStyle(Stanford.black)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: AllTasksWorkspaceList.rowHeight)
            .background(fill, in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(choice.name)
        .accessibilityLabel(choice.name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var fill: Color {
        if isSelected { return Stanford.selectionFill }
        return isHovered ? Color.primary.opacity(0.04) : .clear
    }
}
