import SwiftUI

/// A new connection: a name that the person chooses, then what the service asks
/// for. What is typed as a key lives here until it goes to the Keychain.
struct ConnectionPageNew: View {
    let state: CapabilityPagesState
    let entry: CapabilityEntry
    let actions: CapabilityPageActions

    @State private var form: ConnectionForm
    @State private var error: String?
    @FocusState private var isNameFocused: Bool

    init(state: CapabilityPagesState, entry: CapabilityEntry, actions: CapabilityPageActions) {
        self.state = state
        self.entry = entry
        self.actions = actions
        _form = State(initialValue: ConnectionForm(
            kind: entry.accountKinds.first,
            workspace: state.origin?.id ?? actions.currentWorkspace ?? actions.workspaces.first?.id
        ))
    }

    var body: some View {
        CapabilityPageScroll { _ in
            CapabilityPageTitle(
                mark: CapabilityMark(capabilityID: entry.id, name: entry.name, symbolName: entry.symbolName),
                size: 40, title: "New connection", detail: entry.name
            ) { EmptyView() }
            if let kind = form.kind {
                VStack(alignment: .leading, spacing: 16) {
                    fields(kind)
                    if let error { CapabilityErrorText(error) }
                    buttons(kind)
                }
            } else {
                Text("\(entry.name) needs no connection.")
                    .font(Stanford.ui(15))
                    .foregroundStyle(Stanford.textSecondary)
            }
        }
        .onAppear { isNameFocused = true }
        .onChange(of: form) { error = nil }
        .onDisappear { form.clearKeys() }
    }

    private func fields(_ kind: CapabilityConnectionKind) -> some View {
        let serviceType = entry.serviceType(ofComponent: kind.id)
        return CapabilityPart("Connection", detail: startsIn) {
            if entry.accountKinds.count > 1 {
                CapabilityFormRow("Service", isFirst: true) {
                    Picker("Service", selection: kindID) {
                        ForEach(entry.accountKinds) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            CapabilityFormRow(
                "Name", detail: "What you and your tasks call this connection", isFirst: entry.accountKinds.count < 2
            ) {
                CapabilityTextField(
                    "Name", prompt: "For example: Team \(entry.name)", text: $form.name, onSubmit: submit
                )
                .focused($isNameFocused)
            }
            ForEach(kind.fields.filter { $0.kind != .setting }) { field in
                let words = ConnectionFieldWords.words(for: field, serviceType: serviceType)
                CapabilityFormRow(words.title, detail: words.detail) {
                    switch field.kind {
                    case .secret:
                        CapabilitySecretField(words.title, prompt: words.prompt, text: text(of: field))
                            .onSubmit(submit)
                    case .address, .identifier, .setting:
                        CapabilityTextField(words.title, prompt: words.prompt, text: text(of: field), onSubmit: submit)
                    }
                }
            }
            // A connection that no workspace has cannot be kept.
            if actions.workspaces.isEmpty {
                CapabilityFormRow("Use it in", detail: "Add a workspace first", valueWidth: nil) { EmptyView() }
            } else if state.origin == nil {
                CapabilityFormRow("Use it in", detail: "You can turn it on in more workspaces later") {
                    Picker("Use it in", selection: $form.workspace) {
                        ForEach(actions.workspaces) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .labelsHidden()
                }
            }
        }
    }

    private func buttons(_ kind: CapabilityConnectionKind) -> some View {
        HStack(spacing: 8) {
            CapabilityPrimaryButton("Save and check", action: submit).disabled(!form.isComplete)
            CapabilityQuietButton("Cancel") {
                form.clearKeys()
                state.goUp()
            }
            if let secret = kind.fields.first(where: { $0.kind == .secret }) {
                let serviceType = entry.serviceType(ofComponent: kind.id)
                Text(CapabilityKeyCopy.beforeSaving(
                    serviceType: serviceType,
                    keyTitle: ConnectionFieldWords.words(for: secret, serviceType: serviceType).title
                ))
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var startsIn: String {
        guard let name = actions.workspaces.first(where: { $0.id == form.workspace })?.name else { return "" }
        return "It starts on in \(name), and off everywhere else"
    }

    private var kindID: Binding<String> {
        Binding(
            get: { form.kind?.id ?? "" },
            set: { id in form.choose(entry.accountKinds.first { $0.id == id }) }
        )
    }

    private func text(of field: CapabilityConnectionField) -> Binding<String> {
        Binding(get: { form[field] }, set: { form[field] = $0 })
    }

    private func submit() {
        guard form.isComplete, let kind = form.kind, let workspace = form.workspace else { return }
        guard !entry.connections.contains(where: { $0.name.caseInsensitiveCompare(form.trimmedName) == .orderedSame }) else {
            error = "You already have a connection called \(form.trimmedName). Choose another name."
            return
        }
        error = actions.addConnection(form.draft, entry.id, kind.id, workspace)
        if error == nil { form.clearKeys() }
    }
}

/// What was typed for a new connection. It is not `Codable` and has no
/// description, so a key in it does not end in a log.
struct ConnectionForm: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    private(set) var kind: CapabilityConnectionKind?
    var name = ""
    var address = ""
    var workspace: UUID?
    private var values: [String: String] = [:]

    init(kind: CapabilityConnectionKind?, workspace: UUID?) {
        self.workspace = workspace
        choose(kind)
    }

    var description: String { "ConnectionForm" }
    var debugDescription: String { description }

    mutating func choose(_ kind: CapabilityConnectionKind?) {
        guard kind != self.kind else { return }
        self.kind = kind
        values = [:]
        address = kind?.defaultAddress ?? ""
    }

    subscript(field: CapabilityConnectionField) -> String {
        get { field.kind == .address ? address : values[field.key] ?? "" }
        set { if field.kind == .address { address = newValue } else { values[field.key] = newValue } }
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var isComplete: Bool {
        guard let kind, workspace != nil, !trimmedName.isEmpty else { return false }
        return kind.fields.allSatisfy {
            !$0.isRequired || $0.kind == .setting
                || !self[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var draft: CapabilityConnectionDraft {
        CapabilityConnectionDraft(
            name: trimmedName,
            address: ConnectionAddress.complete(address),
            values: values
                .mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.value.isEmpty }
        )
    }

    mutating func clearKeys() {
        for field in kind?.fields ?? [] where field.kind == .secret { values[field.key] = nil }
    }
}
