import SwiftUI
import ASTRACore

/// The page of one capability: what it is, its connections, and what tasks can
/// do with it. Each connection has a page of its own.
struct CapabilityPage: View {
    let state: CapabilityPagesState
    let entry: CapabilityEntry
    let actions: CapabilityPageActions

    @Environment(\.capabilityAttention) private var attention
    @State private var removal: CapabilityRemoval?

    var body: some View {
        let guide = CapabilityGuide.guide(for: entry.package)
        CapabilityPageScroll { isWide in
            title(guide)
            if let removal {
                CapabilityQuestion(
                    question: removal.question, effects: removal.effects, verb: "Remove", cancel: { self.removal = nil },
                    confirm: {
                        self.removal = nil
                        actions.remove(removal)
                    }
                )
            }
            HStack(alignment: .top, spacing: 36) {
                VStack(alignment: .leading, spacing: 28) { main(guide) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                if isWide { CapabilitySideFacts(facts: facts(guide)).frame(width: 180, alignment: .leading) }
            }
            if !isWide { CapabilityFactsCard(facts: facts(guide)) }
        }
        .onAppear { state.newArrived() }
    }

    // MARK: Title

    private func title(_ guide: CapabilityGuide?) -> some View {
        CapabilityPageTitle(
            mark: CapabilityMark(capabilityID: entry.id, name: entry.name, symbolName: entry.symbolName),
            size: 60, title: entry.name,
            detail: "By \(AllCapabilitiesContent.maker(of: entry)) · \(AllCapabilitiesContent.summary(of: entry))"
        ) {
            switch entry.newVersion {
            case .installed:
                CapabilityPrimaryButton("Update to \(entry.version)") { actions.update(entry.id) }
                    .help("Changes it in every workspace that uses it")
            case .offered(let version):
                CapabilityPrimaryButton("Get \(version)…") { state.addition = .source }
                    .help("\(entry.source) has a newer version")
            case nil:
                EmptyView()
            }
            Menu {
                if entry.isInstalled { Button("All settings…") { actions.openAllSettings(entry.id) } }
                if entry.canRemove || !entry.isInstalled {
                    if entry.isInstalled { Divider() }
                    Button("Remove from ASTRA…", role: .destructive) { removal = actions.askToRemove(entry.id) }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(Stanford.ui(14, weight: .semibold))
                    .foregroundStyle(Stanford.black)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More")
            .accessibilityLabel("More for \(entry.name)")
        }
    }

    // MARK: Main column

    @ViewBuilder
    private func main(_ guide: CapabilityGuide?) -> some View {
        if !entry.isInstalled {
            CapabilityPart("Not on this Mac") {
                Text("Its files are gone, so tasks cannot use it. Add it again, or remove it.")
                    .font(Stanford.ui(15))
                    .foregroundStyle(Stanford.black)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 12)
            }
        }
        // The row of the list says that it needs the person, so the page says
        // for what.
        if let problem = attention?.problem(forCapability: entry.id) {
            CapabilityPart(problem.need == .signIn ? "Sign-in" : "Setup") {
                CapabilityRepairNotice(problem: problem, place: .row)
            }
        } else if entry.accountKinds.isEmpty {
            signIn(guide)
        }
        if entry.listsConnections { connections }
        if entry.accountKinds.isEmpty {
            settings
            CapabilityWorkspacesPart(
                workspaces: entry.onIn.map(CapabilityWorkspaceRef.init), opened: entry.id,
                choices: entry.isInstalled ? actions.workspaces : [],
                turnOn: { actions.turnOn(entry.id, $0) }, open: actions.openWorkspace
            )
        }
        instructions
        if let guide {
            CapabilityPart("What tasks can do", detail: guide.actionsDetail) {
                ForEach(Array(guide.actions.enumerated()), id: \.offset) { index, action in
                    CapabilityFormRow(action.title, isFirst: index == 0, valueWidth: 270) {
                        Text(action.rule)
                            .font(Stanford.ui(14))
                            .foregroundStyle(Stanford.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            CapabilityPart("What you can ask", detail: "Examples of requests for a task") {
                ForEach(Array(guide.examples.enumerated()), id: \.offset) { index, example in
                    if index > 0 { Divider() }
                    Text(example)
                        .font(Stanford.ui(15))
                        .foregroundStyle(Stanford.black)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                }
            }
        }
    }

    private var connections: some View {
        CapabilityPart(
            "Connections",
            detail: entry.connections.count > 1 ? "Each one has its own account, key and settings" : ""
        ) {
            ForEach(entry.connections) { connection in
                CapabilityConnectionRow(
                    connection: connection, detail: entry.line(for: connection),
                    problem: attention?.problem(forConnection: connection.id),
                    open: { actions.show(.connection(connection.id, of: entry.id)) }
                )
                if !entry.accountKinds.isEmpty || connection.id != entry.connections.last?.id { Divider() }
            }
            if !entry.accountKinds.isEmpty { addConnection }
        }
    }

    private var addConnection: some View {
        Button { actions.show(.newConnection(of: entry.id)) } label: {
            HStack(spacing: 12) {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: CapabilityStateIcon.width)
                Text(entry.connections.isEmpty ? "Add a connection" : "Add another connection")
                    .font(Stanford.ui(14, weight: .semibold))
                Spacer(minLength: 0)
            }
            .foregroundStyle(Stanford.interactive)
            .frame(height: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// The program that keeps the sign-in. ASTRA does not know that it works:
    /// it only hears when it does not.
    @ViewBuilder
    private func signIn(_ guide: CapabilityGuide?) -> some View {
        if let program = guide?.signInProgram {
            CapabilityPart("Sign-in") {
                Text("Tasks use the account that \(program) uses on this Mac. ASTRA keeps no password.")
                    .font(Stanford.ui(15))
                    .foregroundStyle(Stanford.black)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 12)
            }
        }
    }

    /// The plain values of a capability with one connection and no account,
    /// such as the default project of Google Cloud.
    @ViewBuilder
    private var settings: some View {
        if entry.connections.count == 1, let connection = entry.connections.first {
            let fields = entry.kind(of: connection)?.fields.filter { $0.kind == .setting } ?? []
            if !fields.isEmpty {
                CapabilityPart("Settings", detail: "A change applies in every workspace that uses it") {
                    ConnectionSettingRows(
                        connection: connection, fields: fields,
                        serviceType: entry.serviceType(ofComponent: connection.componentID),
                        startsCard: true, actions: actions,
                        onLateFailure: { state.failedLate($1, of: $0) }
                    )
                }
            }
        }
    }

    /// The text that tasks read, of a capability that somebody else wrote.
    @ViewBuilder
    private var instructions: some View {
        let text = Self.instructions(of: entry.package)
        if !text.isEmpty {
            CapabilityPart(
                "What tasks should know",
                detail: entry.isYours ? "Written by its author" : "Read it before you turn it on. Tasks do what it says."
            ) {
                ScrollView {
                    Text(text)
                        .font(Stanford.ui(15))
                        .lineSpacing(3)
                        .foregroundStyle(Stanford.black)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 14)
                }
                .frame(maxHeight: 320)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    static func instructions(of package: PluginPackage) -> String {
        guard package.sourceMetadata?.kind != "built-in" else { return "" }
        return package.skills
            .map { $0.behaviorInstructions.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    // MARK: Facts

    private func facts(_ guide: CapabilityGuide?) -> [CapabilityFact] {
        CapabilityFact.facts(for: entry, guide: guide)
    }
}

// MARK: - Facts

struct CapabilityFact: Equatable, Identifiable {
    let title: String
    let value: String
    var id: String { title }

    static func facts(for entry: CapabilityEntry, guide: CapabilityGuide?) -> [CapabilityFact] {
        let package = entry.package
        let keyed = package.connectors.filter { !$0.credentialHints.isEmpty }
        return [
            CapabilityFact(title: "Version", value: entry.version),
            CapabilityFact(title: "Includes", value: includes(package)),
            CapabilityFact(
                title: "Keys", value: keyed.isEmpty ? "" : CapabilityKeyCopy.summary(serviceTypes: keyed.map(\.serviceType))
            ),
            CapabilityFact(title: "Sign-in", value: guide?.signInProgram.map { "On this Mac, with \($0)" } ?? "")
        ]
        .filter { !$0.value.isEmpty }
    }

    /// What is inside, without the parts a person has no name for.
    static func includes(_ package: PluginPackage) -> String {
        let parts: [String?] = [
            counted(package.skills.count, "skill"), counted(package.localTools.count, "tool"),
            counted(package.mcpServers.count, "MCP server"), counted(package.templates.count, "template")
        ]
        return parts.compactMap { $0 }.joined(separator: ", ")
    }

    private static func counted(_ count: Int, _ name: String) -> String? {
        guard count > 0 else { return nil }
        return count == 1 ? "1 \(name)" : "\(count) \(name)s"
    }
}

private struct CapabilitySideFacts: View {
    let facts: [CapabilityFact]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(facts) { fact in
                VStack(alignment: .leading, spacing: 2) {
                    Text(fact.title).font(Stanford.ui(13)).foregroundStyle(Stanford.textSecondary)
                    Text(fact.value).font(Stanford.ui(14)).foregroundStyle(Stanford.black)
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.top, 2)
    }
}

private struct CapabilityFactsCard: View {
    let facts: [CapabilityFact]

    var body: some View {
        CapabilityPart("Information") {
            ForEach(facts) { fact in
                CapabilityFormRow(fact.title, isFirst: fact.id == facts.first?.id) {
                    Text(fact.value)
                        .font(Stanford.ui(14))
                        .foregroundStyle(Stanford.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

// MARK: - A connection in the page of its capability

/// Does it work, where it goes, and who uses it.
private struct CapabilityConnectionRow: View {
    let connection: CapabilityConnection
    let detail: String
    let problem: CapabilityProblem?
    let open: () -> Void

    var body: some View {
        if let problem {
            HStack(spacing: 10) {
                CapabilityRepairNotice(problem: problem, place: .row, onOpen: open)
                Button(action: open) { chevron.frame(height: 40).contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .help("Open \(connection.name)")
                    // The text of the notice is the same button.
                    .accessibilityHidden(true)
            }
        } else {
            Button(action: open) {
                HStack(spacing: 12) {
                    CapabilityStateIcon(ConnectionCheckText.mark(of: connection))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(connection.name).font(Stanford.ui(15, weight: .semibold)).foregroundStyle(Stanford.black)
                        if !detail.isEmpty {
                            Text(detail).font(Stanford.ui(13)).foregroundStyle(Stanford.textSecondary)
                        }
                    }
                    .lineLimit(1)
                    .truncationMode(.middle)
                    Spacer(minLength: 12)
                    let inUse = connection.onIn.filter { !$0.isArchived }
                    if inUse.isEmpty {
                        Text("Not in use").font(Stanford.ui(13)).foregroundStyle(Stanford.textSecondary).fixedSize()
                    } else {
                        CapabilityWorkspaceTiles(inUse.map(CapabilityWorkspaceRef.init))
                    }
                    chevron
                }
                .frame(height: 60)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open \(connection.name)")
        }
    }

    private var chevron: some View { CapabilityChevron() }
}

struct CapabilityChevron: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Stanford.textTertiary)
            .frame(width: 20)
            .accessibilityHidden(true)
    }
}
