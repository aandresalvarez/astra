import SwiftUI
import ASTRACore

/// The page of a new capability, and of the change of one: what it is called,
/// what tasks should know, and what it needs to work. The window keeps what is
/// typed here until it is saved or canceled.
struct CapabilityNewPage: View {
    let state: CapabilityPagesState
    let route: CapabilityRoute
    /// The one that changes. Nil for a new one, and for one that was removed
    /// while the person changed it.
    let entry: CapabilityEntry?
    let actions: CapabilityPageActions
    private let model: CapabilityNewModel

    @FocusState private var isNameFocused: Bool

    init(state: CapabilityPagesState, route: CapabilityRoute, entry: CapabilityEntry? = nil, actions: CapabilityPageActions) {
        self.state = state
        self.route = route
        self.entry = entry
        self.actions = actions
        model = state.form(at: route, editing: entry?.package, tools: actions.formTools)
    }

    var body: some View {
        CapabilityPageScroll { _ in
            Group {
                VStack(alignment: .leading, spacing: 12) {
                    title
                    if let conflict = model.conflict { CapabilityNewConflictNote(conflict: conflict).id(conflict) }
                }
                if model.form.startsWithServer {
                    CapabilityPart(CapabilityNewWords.title(.server), detail: CapabilityNewWords.detail(.server)) {
                        CapabilityNewServerField(model: model, startsWithCursor: true).padding(.vertical, 14)
                    }
                }
                names
                CapabilityNewTextPart(model: model)
                if !model.isEditing, !model.form.startsWithServer { CapabilityNewNeeds(model: model) }
            }
            .disabled(model.isSaving)
            buttons
        }
        .background { saveShortcut }
        .onAppear(perform: appear)
        .onDisappear { model.stopChecking() }
        .onChange(of: entry?.package) { model.follow(entry?.package) }
        .onChange(of: model.isSaving) { model.follow(entry?.package) }
        .task { await model.findWriter() }
    }

    // MARK: Parts

    private var title: some View {
        let package = model.form.editing
        return CapabilityPageTitle(
            mark: CapabilityMark(
                capabilityID: package?.id ?? "", name: package?.name ?? "",
                symbolName: entry?.symbolName ?? package?.icon ?? CapabilityMark.fallbackSymbolName
            ),
            size: 40, title: package.map { CapabilityNewWords.editTitle($0.name) } ?? CapabilityNewWords.newTitle,
            detail: model.isEditing ? CapabilityNewWords.editDetail : CapabilityNewWords.newDetail
        ) { EmptyView() }
    }

    /// The first card has no title: its two names say what it is.
    private var names: some View {
        WorkspacePageCard {
            CapabilityFormRow("Name", detail: CapabilityNewWords.nameDetail, isFirst: true, valueWidth: 420) {
                CapabilityTextField("Name", prompt: CapabilityNewWords.nameHint, text: model.binding(\.name))
                    .focused($isNameFocused)
            }
            CapabilityFormRow("What it does", detail: CapabilityNewWords.lineDetail, valueWidth: 420) {
                CapabilityTextField("What it does", prompt: CapabilityNewWords.lineHint, text: model.binding(\.line))
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            CapabilityPrimaryButton(CapabilityNewWords.saveTitle(model.form), isBusy: model.isSaving, action: save)
                .disabled(!model.canSave)
                .keyboardShortcut(.return, modifiers: .command)
                .help("\(CapabilityNewWords.saveTitle(model.form)) (⌘S)")
            CapabilityQuietButton("Cancel") { state.cancelForm(at: route) }.disabled(model.isSaving)
            if !model.isEditing {
                Text(CapabilityNewWords.startsOff)
                    .font(Stanford.ui(13))
                    .foregroundStyle(Stanford.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// A button has one shortcut, and people save with both.
    private var saveShortcut: some View {
        Button(action: save) { Color.clear.frame(width: 0, height: 0) }
            .buttonStyle(.plain)
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!model.canSave)
            .focusable(false)
            .opacity(0)
            .accessibilityHidden(true)
    }

    // MARK: What happens

    /// A change opens to be read, so no field has the cursor then.
    private func appear() {
        model.follow(entry?.package)
        if !model.isEditing, !model.form.startsWithServer { isNameFocused = true }
    }

    private func save() {
        model.save(with: { await actions.save($0, route) }, then: { state.formSaved(at: route, as: $0) })
    }
}

/// What happened to it in another window. It is said before the person saves, and
/// also to someone who does not see it come.
private struct CapabilityNewConflictNote: View {
    let conflict: CapabilityNewConflict

    var body: some View {
        CapabilityNewNote(conflict.words, mark: .attention)
            .textSelection(.enabled)
            .onAppear { AccessibilityNotification.Announcement(conflict.words).post() }
    }
}

/// The text that tasks read, and the offer to write a first one.
private struct CapabilityNewTextPart: View {
    let model: CapabilityNewModel

    var body: some View {
        let need = model.form.need
        CapabilityPart(CapabilityNewWords.textTitle, detail: CapabilityNewWords.textDetail(need)) {
            draft.frame(height: 20)
        } content: {
            CapabilityNewTextEditor(
                label: CapabilityNewWords.textTitle, prompt: CapabilityNewWords.textHint(need),
                minimumLines: need == .server ? 3 : 6, text: model.binding(\.instructions), firstDraft: model.firstDraft,
                isBeingWritten: model.isWriting
            )
            .padding(.vertical, 14)
            if let error = model.writingError { CapabilityErrorText(error).padding(.bottom, 12) }
        }
    }

    @ViewBuilder
    private var draft: some View {
        if model.isWriting {
            Button(action: model.stopWriting) { CapabilityNewNote(CapabilityNewWords.writing, mark: .busy) }
                .buttonStyle(.plain)
                .help("Stop")
                .accessibilityHint("Stops it")
        } else if model.offersDraft {
            WorkspacePageVerb(CapabilityNewWords.writeDraft, action: model.writeDraft)
                .help(CapabilityNewWords.writeDraftHelp)
        }
    }
}

/// A quiet line that says what ASTRA found, or what it is doing.
struct CapabilityNewNote: View {
    enum Mark { case good, busy, attention, none }

    private let text: String
    private let mark: Mark

    init(_ text: String, mark: Mark = .none) {
        self.text = text
        self.mark = mark
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            switch mark {
            case .good:
                Image(systemName: "checkmark.circle").foregroundStyle(Stanford.statusHealthy).accessibilityHidden(true)
            case .busy:
                Image(systemName: "circle.dotted").foregroundStyle(Stanford.interactive).accessibilityHidden(true)
            case .attention:
                Image(systemName: "exclamationmark.circle").foregroundStyle(Stanford.statusWarn).accessibilityHidden(true)
            case .none:
                EmptyView()
            }
            Text(text)
                .foregroundStyle(mark == .none ? Stanford.textSecondary : Stanford.black)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(Stanford.ui(13))
        .frame(minHeight: 24)
        .contentShape(Rectangle())
    }
}

extension CapabilityNewModel {
    /// For a field: what is typed goes through the one place that knows what
    /// follows from it.
    func binding<Value>(_ field: WritableKeyPath<CapabilityForm, Value>) -> Binding<Value> {
        Binding(get: { self.form[keyPath: field] }, set: { value in self.change { $0[keyPath: field] = value } })
    }
}
