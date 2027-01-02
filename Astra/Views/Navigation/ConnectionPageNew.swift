import SwiftUI

/// A new connection: a name that the person chooses, then what the service asks
/// for. The window keeps what is typed here until it is saved or canceled. Only
/// what is typed as a key lives here, until it goes to the Keychain.
struct ConnectionPageNew: View {
    let state: CapabilityPagesState
    let entry: CapabilityEntry
    let actions: CapabilityPageActions

    @State private var keys = ConnectionKeys()
    @State private var error: String?
    @FocusState private var isNameFocused: Bool

    /// As the person left it, for the services and the workspaces that are there
    /// now.
    private var form: ConnectionForm {
        get {
            (state.connectionForm(of: entry.id) ?? ConnectionForm()).opened(
                kinds: entry.accountKinds, workspaces: actions.workspaces.map(\.id),
                start: actions.startWorkspace(from: state.origin?.id), asksForWorkspace: state.origin == nil
            )
        }
        nonmutating set { state.setConnectionForm(newValue, of: entry.id) }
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
        .onChange(of: keys) { error = nil }
        .onDisappear { keys.clear() }
    }

    private func fields(_ kind: CapabilityConnectionKind) -> some View {
        let serviceType = entry.serviceType(ofComponent: kind.id)
        return CapabilityPart("Connection", detail: startsIn) {
            if entry.accountKinds.count > 1 {
                CapabilityFormRow("Service", isFirst: true) {
                    MenuField("Service", selection: kindID, values: entry.accountKinds.map(\.id)) { id in
                        entry.accountKinds.first { $0.id == id }?.name ?? ""
                    }
                    .fixedSize()
                }
            }
            CapabilityFormRow(
                "Name", detail: "What you and your tasks call this connection", isFirst: entry.accountKinds.count < 2
            ) {
                CapabilityTextField(
                    "Name", prompt: "For example: Team \(entry.name)", text: binding(\.name), onSubmit: submit
                )
                .focused($isNameFocused)
            }
            ForEach(kind.fields.filter { $0.kind != .setting }) { field in
                let words = ConnectionFieldWords.words(for: field, serviceType: serviceType)
                CapabilityFormRow(words.title, detail: words.detail) {
                    switch field.kind {
                    case .secret:
                        CapabilitySecretField(words.title, prompt: words.prompt, text: key(of: field))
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
                    MenuField("Use it in", selection: binding(\.workspace), values: actions.workspaces.map { $0.id }) { id in
                        actions.workspaces.first { $0.id == id }?.name ?? "Choose a workspace"
                    }
                }
            }
        }
    }

    private func buttons(_ kind: CapabilityConnectionKind) -> some View {
        HStack(spacing: 8) {
            CapabilityPrimaryButton("Save and check", action: submit).disabled(!form.isComplete(with: keys))
            CapabilityQuietButton("Cancel") {
                keys.clear()
                state.cancelConnection(of: entry.id)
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
            set: { id in
                form.choose(entry.accountKinds.first { $0.id == id })
                keys.clear()
            }
        )
    }

    private func binding<Value>(_ part: WritableKeyPath<ConnectionForm, Value>) -> Binding<Value> {
        Binding(get: { form[keyPath: part] }, set: { form[keyPath: part] = $0 })
    }

    private func text(of field: CapabilityConnectionField) -> Binding<String> {
        Binding(get: { form[field] }, set: { form[field] = $0 })
    }

    private func key(of field: CapabilityConnectionField) -> Binding<String> {
        Binding(get: { keys[field] }, set: { keys[field] = $0 })
    }

    private func submit() {
        let form = form
        guard form.isComplete(with: keys), let kind = form.kind, let workspace = form.workspace else { return }
        guard !entry.connections.contains(where: { $0.name.caseInsensitiveCompare(form.trimmedName) == .orderedSame }) else {
            error = "You already have a connection called \(form.trimmedName). Choose another name."
            return
        }
        error = actions.addConnection(form.draft(with: keys), entry.id, kind.id, workspace)
        if error == nil { keys.clear() }
    }
}

/// What was typed as a key for a new connection. It is not `Codable` and has no
/// description, so a key in it does not end in a log.
struct ConnectionKeys: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    private var values: [String: String] = [:]

    var description: String { "ConnectionKeys" }
    var debugDescription: String { description }

    subscript(field: CapabilityConnectionField) -> String {
        get { values[field.key] ?? "" }
        set { values[field.key] = newValue }
    }

    mutating func clear() { values = [:] }
}

/// What was typed for a new connection, without its keys: it can wait in the
/// window for a long time. It does not say what is in it either.
struct ConnectionForm: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    private(set) var kind: CapabilityConnectionKind?
    var name = ""
    var address = ""
    var workspace: UUID?
    private var values: [String: String] = [:]

    init(kind: CapabilityConnectionKind? = nil, workspace: UUID? = nil) {
        self.workspace = workspace
        choose(kind)
    }

    var description: String { "ConnectionForm" }
    var debugDescription: String { description }

    /// For a page that opens. The capability can offer other services than
    /// before. Someone who comes from a workspace makes the connection there,
    /// and is not asked; otherwise the answer stays while that workspace is
    /// there.
    func opened(
        kinds: [CapabilityConnectionKind], workspaces: [UUID], start: UUID?, asksForWorkspace: Bool
    ) -> ConnectionForm {
        var form = self
        form.choose(kinds.first { $0.id == kind?.id } ?? kinds.first)
        let keepsWorkspace = asksForWorkspace && workspace.map(workspaces.contains) == true
        if !keepsWorkspace { form.workspace = start }
        return form
    }

    /// Whether the person typed something. A choice alone is no work yet.
    var isUnsaved: Bool {
        !name.isEmpty || address != (kind?.defaultAddress ?? "") || values.contains { !$0.value.isEmpty }
    }

    mutating func choose(_ kind: CapabilityConnectionKind?) {
        guard kind != self.kind else { return }
        self.kind = kind
        values = [:]
        address = kind?.defaultAddress ?? ""
    }

    subscript(field: CapabilityConnectionField) -> String {
        get { field.kind == .address ? address : values[field.key] ?? "" }
        set {
            switch field.kind {
            case .address: address = newValue
            case .identifier, .setting: values[field.key] = newValue
            // It belongs in `ConnectionKeys`.
            case .secret: break
            }
        }
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    func isComplete(with keys: ConnectionKeys) -> Bool {
        guard let kind, workspace != nil, !trimmedName.isEmpty else { return false }
        return kind.fields.allSatisfy {
            !$0.isRequired || $0.kind == .setting
                || !($0.kind == .secret ? keys[$0] : self[$0]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    func draft(with keys: ConnectionKeys) -> CapabilityConnectionDraft {
        var values = values
        for field in kind?.fields ?? [] where field.kind == .secret { values[field.key] = keys[field] }
        return CapabilityConnectionDraft(
            name: trimmedName,
            address: ConnectionAddress.complete(address),
            values: values
                .mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.value.isEmpty }
        )
    }
}
