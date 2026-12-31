import SwiftUI

/// What the page of one connection does while it is open. No key is ever here.
@MainActor
@Observable
final class ConnectionPageModel {
    /// The answer itself comes with the connection. It is forgotten there when
    /// it is no longer about the same key or address.
    private(set) var isChecking = false
    /// The email and the like, which live in the Keychain. Nil until they are read.
    private(set) var identifiers: CapabilityConnectionIdentifiers?
    /// The key that the person replaces.
    var replacing: String?
    var removal: CapabilityRemoval?
    /// A removed connection has nothing to save, also not what is still typed.
    private(set) var isRemoved = false
    @ObservationIgnored private var checks = 0

    /// Its own task: a person who leaves the page does not turn the answer into
    /// "no answer".
    func startCheck(_ id: UUID, _ actions: CapabilityPageActions) {
        checks += 1
        let turn = checks
        isChecking = true
        Task {
            await actions.check(id)
            if turn == checks { isChecking = false }
        }
    }

    func readIdentifiers(_ id: UUID, _ actions: CapabilityPageActions) async {
        let read = await actions.identifiers(id)
        guard !Task.isCancelled else { return }
        identifiers = read
    }

    func saved(identifier: String, _ value: String) { identifiers?.saved(value, forKey: identifier) }

    func remove(_ removal: CapabilityRemoval, state: CapabilityPagesState, _ actions: CapabilityPageActions) {
        self.removal = nil
        isRemoved = true
        actions.remove(removal)
        if state.failure != nil { isRemoved = false }
    }
}

/// One connection: does it work, its account and key, and who uses it.
struct ConnectionPage: View {
    let state: CapabilityPagesState
    let entry: CapabilityEntry
    let connection: CapabilityConnection
    let actions: CapabilityPageActions

    @Environment(\.capabilityAttention) private var attention
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var model = ConnectionPageModel()
    @State private var isAdvancedOpen = false

    var body: some View {
        CapabilityPageScroll { _ in
            CapabilityPageTitle(
                mark: CapabilityMark(capabilityID: entry.id, name: entry.name, symbolName: entry.symbolName),
                size: 40, title: connection.name, detail: "\(entry.name) connection"
            ) { EmptyView() }
            account
            CapabilityWorkspacesPart(
                workspaces: connection.onIn.map(CapabilityWorkspaceRef.init), values: projects,
                opened: connection.id.uuidString, choices: entry.isInstalled ? actions.workspaces : [],
                turnOn: { actions.turnOnConnection(connection.id, entry.id, $0) }, open: actions.openWorkspace
            )
            advanced
        }
        .task(id: reading) { await model.readIdentifiers(connection.id, actions) }
        .onAppear {
            let isNew = state.newConnection == connection.id
            state.newArrived()
            if isNew, connection.canCheck { model.startCheck(connection.id, actions) }
        }
    }

    /// The email is read again after each check and each repair: another page
    /// may have saved a new one.
    private struct Reading: Hashable {
        let connection: UUID
        let checked: Date?
        let needsRepair: Bool
    }

    private var reading: Reading {
        Reading(
            connection: connection.id, checked: connection.lastCheck?.date,
            needsRepair: attention?.problem(forConnection: connection.id) != nil
        )
    }

    private var serviceType: String { entry.serviceType(ofComponent: connection.componentID) }

    // MARK: Account

    private var account: some View {
        let fields = entry.kind(of: connection)?.fields ?? []
        return CapabilityPart("Connection", detail: "A change here applies in every workspace that uses it") {
            stateRow
            CapabilityFormRow(
                "Name", detail: "What you and your tasks call this connection", isFirst: !showsState
            ) {
                field("Name", prompt: "For example: Team \(entry.name)", value: connection.name) {
                    actions.rename(connection.id, $0)
                }
            }
            if let address = fields.first(where: { $0.kind == .address }) {
                let words = ConnectionFieldWords.words(for: address, serviceType: serviceType)
                CapabilityFormRow(words.title, detail: words.detail) {
                    field(words.title, prompt: words.prompt, value: connection.address) {
                        checked(actions.setAddress(connection.id, $0))
                    }
                }
            }
            ForEach(fields.filter { $0.kind == .identifier }) { identifierRow($0) }
            ForEach(fields.filter { $0.kind == .secret }) { keyRow($0) }
        }
    }

    private func identifierRow(_ field: CapabilityConnectionField) -> some View {
        let words = ConnectionFieldWords.words(for: field, serviceType: serviceType)
        let isUnreadable = model.identifiers?.unreadable.contains(field.key) == true
        return CapabilityFormRow(
            words.title, detail: isUnreadable ? ConnectionCheckText.unreadableIdentifier : words.detail
        ) {
            if let identifiers = model.identifiers {
                self.field(
                    words.title, prompt: words.prompt, value: identifiers.values[field.key] ?? "", isRequired: field.isRequired
                ) { value in
                    let message = actions.saveKeys(connection.id, [field.key: value])
                    if message == nil { model.saved(identifier: field.key, value) }
                    return checked(message)
                }
            } else {
                Text("Reading it from your Keychain…").font(Stanford.ui(13)).foregroundStyle(Stanford.textSecondary)
            }
        }
    }

    /// The key itself is never read for this page.
    private func keyRow(_ field: CapabilityConnectionField) -> some View {
        let words = ConnectionFieldWords.words(for: field, serviceType: serviceType)
        let isReplacing = model.replacing == field.key
        let key = field.isRequired
            ? ConnectionCheckText.keyState(connection.lastCheck, canCheck: connection.canCheck, need: problem?.need)
            : ConnectionCheckText.optionalKey
        return CapabilityFormRow(
            words.title,
            // Without a key, where it comes from says more than where it goes.
            detail: isReplacing || key.isMissing ? words.detail : CapabilityKeyCopy.detail(serviceType: serviceType)
        ) {
            if isReplacing {
                CapabilityKeyField(
                    words.title, prompt: field.isRequired ? words.prompt : "Leave it empty to remove the value",
                    saveTitle: field.isRequired ? "Save key" : "Save", isRequired: field.isRequired
                ) { value in
                    let message = actions.saveKeys(connection.id, [field.key: value])
                    if message == nil { model.replacing = nil }
                    return checked(message)
                } cancel: {
                    model.replacing = nil
                }
            } else {
                Text(key.text)
                    .font(Stanford.ui(key.isSaved ? 15 : 13))
                    .foregroundStyle(Stanford.textSecondary)
                    .accessibilityLabel(key.isSaved ? "Saved" : key.text)
                Spacer(minLength: 8)
                WorkspacePageVerb(key.isMissing ? "Add" : "Replace") { model.replacing = field.key }
                    .accessibilityLabel("\(key.isMissing ? "Add" : "Replace") \(words.title)")
            }
        }
    }

    /// ASTRA checks a connection by itself after each change, so nobody has to
    /// know how a check works.
    private func checked(_ message: String?) -> String? {
        if message == nil, connection.canCheck { model.startCheck(connection.id, actions) }
        return message
    }

    private func field(
        _ label: String, prompt: String, value: String, isRequired: Bool = true, save: @escaping (String) -> String?
    ) -> some View {
        CapabilityCommitField(label, prompt: prompt, value: value, isRequired: isRequired) { text in
            model.isRemoved ? nil : save(text)
        } onLateFailure: { message in
            state.failedLate(message, of: "\(label) of \(connection.name)")
        }
    }

    // MARK: State

    private var problem: CapabilityProblem? {
        model.isChecking ? nil : attention?.problem(forConnection: connection.id)
    }

    private var showsState: Bool { connection.canCheck || problem != nil || connection.obstacle != nil }

    @ViewBuilder
    private var stateRow: some View {
        if let problem {
            CapabilityRepairNotice(problem: problem, place: .row)
        } else if let obstacle = connection.obstacle {
            // A check that works says nothing here: no task gets it.
            HStack(spacing: 12) {
                CapabilityStateIcon(ConnectionCheckText.mark(of: connection))
                Text(obstacle.sentence)
                    .font(Stanford.ui(15))
                    .foregroundStyle(Stanford.black)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 8)
            .frame(minHeight: 48)
        } else if connection.canCheck {
            let last = connection.lastCheck
            HStack(spacing: 12) {
                CapabilityStateIcon(model.isChecking ? .checking : ConnectionCheckText.mark(for: last))
                if model.isChecking {
                    Text("Checking the connection").font(Stanford.ui(15)).foregroundStyle(Stanford.black)
                } else {
                    // "Just now" must not stay for an hour.
                    TimelineView(.everyMinute) { context in
                        Text(ConnectionCheckText.text(for: last, now: max(context.date, .now)))
                            .font(Stanford.ui(15))
                            .foregroundStyle(Stanford.black)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    WorkspacePageVerb(last == nil ? "Check" : "Check again") {
                        model.startCheck(connection.id, actions)
                    }
                }
            }
            .padding(.vertical, 8)
            .frame(minHeight: 48)
        }
    }

    // MARK: The rest

    /// What a workspace uses in place of the projects of the connection.
    private var projects: [UUID: String] {
        guard connection.takesProjects else { return [:] }
        return Dictionary(
            connection.onIn.filter { !$0.projects.isEmpty }.map { ($0.id, "Projects: \($0.projects)") },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private var advanced: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(AstraMotion.disclosure(reduceMotion: reduceMotion)) { isAdvancedOpen.toggle() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: isAdvancedOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 12)
                    Text("Advanced").font(Stanford.ui(15, weight: .semibold))
                    Text("Most people leave this as it is")
                        .font(Stanford.ui(13))
                        .foregroundStyle(Stanford.textSecondary)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Stanford.black)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Advanced")
            .accessibilityValue(isAdvancedOpen ? "Open" : "Closed")
            if isAdvancedOpen {
                WorkspacePageCard {
                    let settings = entry.kind(of: connection)?.fields.filter { $0.kind == .setting } ?? []
                    ConnectionSettingRows(
                        connection: connection, fields: settings, serviceType: serviceType, startsCard: true,
                        actions: actions, isRemoved: { model.isRemoved },
                        onLateFailure: { state.failedLate($1, of: $0) }
                    )
                    CapabilityFormRow(
                        "More settings", detail: "How it signs in, its notes and its other values",
                        isFirst: settings.isEmpty, valueWidth: nil
                    ) {
                        CapabilityQuietButton("Open the editor…", style: .bordered) {
                            actions.openConnectionEditor(connection.id)
                        }
                    }
                }
            }
            if let removal = model.removal {
                CapabilityQuestion(
                    question: removal.question, effects: removal.effects, verb: "Remove",
                    cancel: { model.removal = nil }, confirm: { model.remove(removal, state: state, actions) }
                )
                .padding(.top, isAdvancedOpen ? 14 : 6)
            } else {
                WorkspacePageVerb("Remove this connection") {
                    model.removal = actions.askToRemoveConnection(connection.id, entry.id)
                }
                .padding(.top, isAdvancedOpen ? 14 : 6)
            }
        }
    }
}

/// The plain values of a connection. Each one can be empty.
struct ConnectionSettingRows: View {
    let connection: CapabilityConnection
    let fields: [CapabilityConnectionField]
    let serviceType: String
    let startsCard: Bool
    let actions: CapabilityPageActions
    var isRemoved: () -> Bool = { false }
    let onLateFailure: (_ field: String, _ message: String) -> Void

    var body: some View {
        ForEach(fields) { field in
            let words = ConnectionFieldWords.words(for: field, serviceType: serviceType)
            CapabilityFormRow(words.title, detail: words.detail, isFirst: startsCard && field.id == fields.first?.id) {
                CapabilityCommitField(
                    words.title, prompt: words.prompt, value: connection.settings[field.key] ?? "", isRequired: false
                ) { text in
                    isRemoved() ? nil : actions.setSetting(connection.id, field.key, text)
                } onLateFailure: { message in
                    onLateFailure("\(words.title) of \(connection.name)", message)
                }
            }
        }
    }
}

// MARK: - What the last check said

enum ConnectionCheckText {
    static func mark(of connection: CapabilityConnection) -> CapabilityStateMark {
        if connection.obstacle != nil { return .needsYou }
        return connection.canCheck ? mark(for: connection.lastCheck) : .plain
    }

    static func mark(for check: CapabilityConnectionCheck?) -> CapabilityStateMark {
        switch check?.result {
        case .works: .works
        case .keyMissing, .keyUnreadable, .keyRefused, .addressProblem: .needsYou
        case .noAnswer, .serviceError, .notCheckable, nil: .unknown
        }
    }

    static func text(
        for check: CapabilityConnectionCheck?, now: Date = .now, calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        guard let check else { return "Not checked yet." }
        let result = check.works ? "Works." : check.sentence
        return "\(result) Checked \(when(check.date, now: now, calendar: calendar, locale: locale))."
    }

    static func when(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        if now.timeIntervalSince(date) < 60 { return "just now" }
        var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar)
        style.timeZone = calendar.timeZone
        let time = date.formatted(style)
        if calendar.isDate(date, inSameDayAs: now) { return "today at \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday at \(time)"
        }
        var day = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, calendar: calendar)
        day.timeZone = calendar.timeZone
        return "on \(date.formatted(day))"
    }

    /// An empty field alone would say that there is no email.
    static let unreadableIdentifier = "ASTRA cannot read the one that is saved. Type it again."

    struct KeyState: Equatable {
        let text: String
        var isSaved = false
        var isMissing = false
    }

    /// Whether it has a value is not known: a check does not need it.
    static let optionalKey = KeyState(text: "Optional, and kept with the keys")

    /// The page never reads the key, so it says only what a check found, here
    /// or in the workspace on screen (`need`).
    static func keyState(
        _ check: CapabilityConnectionCheck?, canCheck: Bool = true, need: CapabilityNeed? = nil
    ) -> KeyState {
        let refused = check?.result == .keyRefused
        if need == .keyUnreadable { return KeyState(text: "ASTRA cannot read it") }
        if need == .key, !refused { return KeyState(text: "No key that works", isMissing: true) }
        return switch check?.result {
        case .keyMissing: KeyState(text: "No key saved", isMissing: true)
        case .keyUnreadable: KeyState(text: "ASTRA cannot read it")
        case .works, .keyRefused, .noAnswer, .serviceError:
            KeyState(text: String(repeating: "•", count: 12), isSaved: true)
        case .addressProblem, .notCheckable, nil:
            KeyState(text: canCheck ? "Not checked yet" : "ASTRA cannot check it")
        }
    }
}
