import SwiftData
import SwiftUI
import ASTRAModels
import ASTRAPersistence

/// The tile, its letters and its color in one row, with a line about the
/// letters under it.
struct WorkspaceTileControl: View {
    @Binding var choice: WorkspaceTileChoice
    let name: String
    let neighbors: WorkspaceTileNeighbors
    /// The color without a choice.
    let automaticColor: WorkspaceTileColor
    var onSubmit: () -> Void = {}

    @FocusState private var isTyping: Bool

    private var look: WorkspaceTileLook { choice.look(name: name, automaticColor: automaticColor) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                WorkspaceTile(look: look, size: 36)
                letters
                WorkspaceTileColorPicker(selection: look.color) { choice.color = $0 }
            }
            // Its height stays without a text, so nothing under it moves.
            Text(WorkspaceTileWords.note(for: choice, name: name, neighbors: neighbors) ?? " ")
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var letters: some View {
        TextField("", text: Binding(
            get: { choice.text(name: name) },
            set: { choice.type($0, name: name) }
        ))
        .textFieldStyle(.plain)
        .autocorrectionDisabled()
        .font(Stanford.ui(15, weight: .semibold))
        .foregroundStyle(Stanford.black)
        .multilineTextAlignment(.center)
        .focused($isTyping)
        .onSubmit(onSubmit)
        .frame(width: 52, height: 36)
        .background(
            Stanford.cardBackground, in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                .strokeBorder(
                    isTyping ? Stanford.focusRing : Stanford.borderRest,
                    lineWidth: isTyping ? Stanford.strokeFocusWidth : 1
                )
        }
        .accessibilityLabel("Letters")
    }
}

/// One color out of five. The group takes the focus as one control and the
/// arrow keys choose, as in a group of radio buttons.
struct WorkspaceTileColorPicker: View {
    let selection: WorkspaceTileColor
    let onSelect: (WorkspaceTileColor) -> Void

    var body: some View {
        HStack(spacing: 6) {
            ForEach(WorkspaceTileColor.allCases) { color in
                swatch(color, isSelected: color == selection)
            }
        }
        .padding(2)
        .focusable()
        .onKeyPress(.leftArrow) { move(by: -1) }
        .onKeyPress(.upArrow) { move(by: -1) }
        .onKeyPress(.rightArrow) { move(by: 1) }
        .onKeyPress(.downArrow) { move(by: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Color")
    }

    private func swatch(_ color: WorkspaceTileColor, isSelected: Bool) -> some View {
        Button { onSelect(color) } label: {
            Circle()
                .fill(color.tint)
                .frame(width: 22, height: 22)
                .overlay {
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Stanford.workspaceTileText)
                    }
                }
                .padding(4)
                .overlay {
                    Circle().strokeBorder(isSelected ? Color.primary : .clear, lineWidth: Stanford.strokeFocusWidth)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The group has the focus, not each color.
        .focusable(false)
        .help(color.title)
        .accessibilityLabel(color.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func move(by offset: Int) -> KeyPress.Result {
        onSelect(Self.color(after: selection, by: offset))
        return .handled
    }

    /// The next color in that direction. The last one leads to the first.
    static func color(after color: WorkspaceTileColor, by offset: Int) -> WorkspaceTileColor {
        let all = WorkspaceTileColor.allCases
        let index = (all.firstIndex(of: color) ?? 0) + offset
        return all[(index % all.count + all.count) % all.count]
    }
}

/// The control as a field of the sheet for a new workspace.
struct NewWorkspaceTileField: View {
    @Binding var draft: NewWorkspaceDraft
    let others: [Workspace]
    var onSubmit: () -> Void = {}

    var body: some View {
        let neighbors = WorkspaceTileNeighbors(others)
        VStack(alignment: .leading, spacing: 7) {
            Text(WorkspaceTileWords.title)
                .font(Stanford.caption(13).weight(.semibold))
                .foregroundStyle(Stanford.black)
            WorkspaceTileControl(
                choice: $draft.tile, name: draft.name, neighbors: neighbors,
                automaticColor: neighbors.freshColor, onSubmit: onSubmit
            )
        }
        // The id that gives a color does not exist yet, so the color on screen
        // is the one that the workspace gets.
        .onAppear { if draft.tile.color == nil { draft.tile.color = neighbors.freshColor } }
    }
}

/// Shows the sheet for the workspace that the menu of the bar named.
struct WorkspaceTilePresentation: ViewModifier {
    @Binding var workspace: Workspace?
    let others: [Workspace]

    func body(content: Content) -> some View {
        content.sheet(item: $workspace) { workspace in
            WorkspaceTileSheet(workspace: workspace, others: others) { self.workspace = nil }
        }
    }
}

/// Changes the letters and the color of a workspace that is there.
struct WorkspaceTileSheet: View {
    let workspace: Workspace
    let onClose: () -> Void

    @Environment(\.modelContext) private var modelContext
    @State private var choice: WorkspaceTileChoice
    private let name: String
    private let automaticColor: WorkspaceTileColor
    private let neighbors: WorkspaceTileNeighbors

    init(workspace: Workspace, others: [Workspace], onClose: @escaping () -> Void) {
        self.workspace = workspace
        self.onClose = onClose
        // A row that was deleted under the sheet cannot be read.
        let isLive = workspace.isLive
        name = isLive ? workspace.name : ""
        automaticColor = isLive ? WorkspaceIdentity.automaticColor(for: workspace.id) : .teal
        neighbors = WorkspaceTileNeighbors(others, except: workspace)
        _choice = State(initialValue: isLive ? WorkspaceTileChoice(workspace) : WorkspaceTileChoice())
    }

    private var isAutomatic: Bool { choice.isAutomatic(name: name, automaticColor: automaticColor) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text(WorkspaceTileWords.title)
                    .font(Stanford.heading(22))
                    .foregroundStyle(Stanford.black)
                    .accessibilityAddTraits(.isHeader)
                Text(name)
                    .font(Stanford.ui(14))
                    .foregroundStyle(Stanford.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            WorkspaceTileControl(
                choice: $choice, name: name, neighbors: neighbors, automaticColor: automaticColor, onSubmit: save
            )
            HStack(spacing: 10) {
                if !isAutomatic {
                    Button("Use automatic") { choice.useAutomatic(color: automaticColor) }
                        .buttonStyle(.plain)
                        .font(Stanford.ui(13, weight: .semibold))
                        .foregroundStyle(Stanford.interactive)
                }
                Spacer(minLength: 0)
                Button("Cancel", action: onClose)
                    .buttonStyle(StanfordButtonStyle(isPrimary: false))
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .buttonStyle(StanfordButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 460)
        .background(Stanford.panelBackground)
    }

    private func save() {
        defer { onClose() }
        guard workspace.isLive, choice.apply(to: workspace) else { return }
        workspace.updatedAt = Date()
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: workspace, modelContext: modelContext)
    }
}
