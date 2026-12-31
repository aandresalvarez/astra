import SwiftData
import SwiftUI
import ASTRACore
import ASTRAModels

/// What the person opened and changed on the Capabilities page. It is gone when
/// they leave the page, and with it the order of the rows.
@MainActor
@Observable
final class WorkspaceCapabilityPageState {
    /// One row at a time: a connection's UUID, or the ID of a capability.
    var openRow: String?
    /// The capabilities whose other connections are unfolded.
    var openGroups = Set<String>()
    var showsFolded = false
    /// The row the person came for.
    let opened: String?
    let changes: WorkspaceCapabilityChanges
    @ObservationIgnored let layout = WorkspaceCapabilityLayout()
    /// The projects that were refused last, by connection. A field that leaves
    /// the screen only says why.
    @ObservationIgnored fileprivate var refusedProjects: [UUID: String] = [:]

    /// The earlier changes that are not finished, whichever page made them.
    /// They stop new ones, so the page shows them as long as they wait.
    @ObservationIgnored private(set) lazy var recovery = givenRecovery ?? PluginStateRecoveryList(isForPages: true)
    @ObservationIgnored private let givenRecovery: PluginStateRecoveryList?
    /// What is in the way of finishing them.
    var recoveryError: String?

    init(
        opened: String? = nil, changes: WorkspaceCapabilityChanges? = nil, recovery: PluginStateRecoveryList? = nil
    ) {
        self.opened = opened
        openRow = opened
        self.changes = changes ?? WorkspaceCapabilityChanges()
        givenRecovery = recovery
    }

    /// Something was finished, here or in another window.
    func recoveryChanged() {
        changes.forgetFinished(waiting: recovery.items.map(\.id), filesWait: recovery.filesWait)
        if recovery.isEmpty { recoveryError = nil }
    }

    func toggle(_ row: String) { openRow = openRow == row ? nil : row }
}

/// "What ASTRA can use in this workspace": one switch for each connection, and
/// one for a capability that needs none.
struct WorkspaceCapabilityPage: View {
    let workspace: Workspace
    let rows: WorkspaceShellCapabilityRows
    let routes: WorkspaceCapabilityRoutes
    /// Nil saves for real. A test says how a change ends.
    private let writer: WorkspaceCapabilityWriter?

    @Environment(\.modelContext) private var modelContext
    @Environment(\.capabilityAttention) private var attention
    @Environment(\.isWorkspaceArchived) private var isArchived
    @Environment(CapabilityDirectory.self) private var directory: CapabilityDirectory?
    @State private var state: WorkspaceCapabilityPageState

    /// `opened` is the row that is unfolded when the page appears. Only a test
    /// gives a state, to read what the page keeps.
    init(
        workspace: Workspace, rows: WorkspaceShellCapabilityRows, routes: WorkspaceCapabilityRoutes,
        opened: String? = nil, writer: WorkspaceCapabilityWriter? = nil, state: WorkspaceCapabilityPageState? = nil
    ) {
        self.workspace = workspace
        self.rows = rows
        self.routes = routes
        self.writer = writer
        _state = State(initialValue: state ?? WorkspaceCapabilityPageState(opened: opened))
    }

    var body: some View {
        if workspace.isLive { liveBody } else { Color.clear }
    }

    private var liveBody: some View {
        let facts = rows.facts(of: workspace)
        // Read once here and handed down, so a row reads no model.
        let shown = facts.map {
            state.layout.arrange(
                WorkspaceCapabilityGroup.all(in: $0, library: WorkspaceCapabilityLibrary(directory)),
                isComplete: directory?.isLoaded ?? true,
                open: state.openGroups, showsFolded: state.showsFolded, opened: state.opened
            )
        }
        return ScrollViewReader { scroll in
            page(shown).onChange(of: shown == nil, initial: true) {
                // The row they came for can be below the end of the window.
                guard let row = state.opened,
                      let section = shown?.sections.first(where: { $0.group.holds(row) }) else { return }
                scroll.scrollTo(section.id)
            }
        }
    }

    private func page(_ shown: WorkspaceCapabilityLayout.Arrangement?) -> some View {
        WorkspacePage {
            WorkspaceCapabilityPageHeader(isEmpty: shown?.sections.isEmpty == true) { routes.openAll(workspace) }
            if let failure = routes.failure {
                WorkspaceCapabilityFailureLine(text: failure.message, onDismiss: routes.dismissFailure)
            }
            // It is there so that the switches work again, and here they do not.
            if !isArchived { recoverySection }
            if let error = state.recoveryError {
                WorkspaceCapabilityFailureLine(text: error) { state.recoveryError = nil }
            }
            if let shown, !shown.sections.isEmpty {
                WorkspacePageCard {
                    ForEach(shown.sections) { section in
                        VStack(alignment: .leading, spacing: 0) {
                            WorkspaceCapabilitySection(
                                section: section, isFirst: section.id == shown.sections.first?.id,
                                workspaceID: workspace.id, workspaceName: workspace.name,
                                state: state, attention: attention, actions: actions
                            )
                        }
                        .id(section.id)
                    }
                    if shown.folded > 0 {
                        WorkspaceCapabilityFoldLine(
                            title: WorkspaceCapabilityWords.foldedCapabilities(shown.folded), isIndented: false
                        ) { state.showsFolded = true }
                    }
                }
            }
        }
        .onChange(of: state.recovery.items) { state.recoveryChanged() }
        .onChange(of: state.recovery.filesWait) { state.recoveryChanged() }
    }

    private var recoverySection: some View {
        PluginStateRecoverySection(
            list: state.recovery,
            onChanged: {
                state.recoveryChanged()
                rows.rebuild(for: workspace)
            },
            onError: {
                state.recoveryError = $0
                AccessibilityNotification.Announcement($0).post()
            }
        )
    }

    private var actions: WorkspaceCapabilityActions {
        WorkspaceCapabilityActions(
            workspace: workspace, rows: rows, directory: directory, state: state, routes: routes,
            writer: writer ?? .saving(in: modelContext)
        )
    }
}

/// The page when nobody else loads its rows.
struct WorkspaceCapabilityLoadingPage: View {
    let workspace: Workspace
    let routes: WorkspaceCapabilityRoutes
    let opened: String?

    @State private var rows = WorkspaceShellCapabilityRows()

    var body: some View {
        WorkspaceCapabilityPage(workspace: workspace, rows: rows, routes: routes, opened: opened)
            .modifier(WorkspaceCapabilityFactsLoader(workspace: workspace, rows: rows))
    }
}

/// What a press on the page does. It is no view, so a test can press.
@MainActor
struct WorkspaceCapabilityActions {
    let workspace: Workspace
    let rows: WorkspaceShellCapabilityRows
    var directory: CapabilityDirectory?
    let state: WorkspaceCapabilityPageState
    let routes: WorkspaceCapabilityRoutes
    let writer: WorkspaceCapabilityWriter
    /// When the person pressed.
    var press: () -> TimeInterval? = { WorkspaceCapabilityChanges.currentPress }

    private struct Gone: LocalizedError {
        var errorDescription: String? { "This Mac does not have it any more. Look in All capabilities." }
    }

    func turn(_ connection: WorkspaceCapabilityGroup.Connection, of group: WorkspaceCapabilityGroup, on: Bool) {
        let outcome = change(connection.id.uuidString, in: group) {
            try writer.setConnection(connection.id, on, package(group.id), workspace)
        }
        // The one thing a person may want to say about it now. A connection of
        // another workspace brings its own projects, so nothing is missing then.
        guard outcome == .saved, on, let saved = rows.facts(of: workspace)?.connection(connection.id),
              saved.isOn, let projects = saved.projects, projects.inUse.isEmpty else { return }
        state.openRow = connection.id.uuidString
    }

    func turn(_ group: WorkspaceCapabilityGroup, on: Bool) {
        change(group.id, in: group) {
            if case .own(let kind, let id, _) = group.item.source {
                try writer.setOwn(kind, id, on, workspace)
            } else {
                try writer.setCapability(package(group.id), on, workspace)
            }
        }
    }

    func makeDefault(_ connection: WorkspaceCapabilityGroup.Connection, of group: WorkspaceCapabilityGroup) {
        change(connection.id.uuidString, in: group) {
            try writer.makeDefault(connection.id, package(group.id), workspace)
        }
    }

    func update(_ group: WorkspaceCapabilityGroup) {
        change(group.id, in: group) { try writer.update(package(group.id)) }
    }

    /// Gives back what to say under the field, or nil when it worked.
    func setProjects(
        _ projects: String, for connection: WorkspaceCapabilityGroup.Connection, of group: WorkspaceCapabilityGroup
    ) -> String? {
        let row = connection.id.uuidString
        // This text takes the place of an older one that waits under the row.
        discardUnsavedProjects(of: connection)
        state.refusedProjects[connection.id] = projects
        // A field saves when the person leaves it, so this is no press that waited.
        let outcome = change(row, in: group, press: nil) {
            try writer.setProjects(projects, connection.id, package(group.id), workspace)
        }
        switch outcome {
        case .saved:
            state.refusedProjects[connection.id] = nil
            return nil
        case .ignored: return "ASTRA is saving another change. Try again."
        case .failed(let message):
            // What may be saved stays under the row, and the field keeps it.
            guard message.isFailure else { return nil }
            state.changes.forget(row)
            return message.text
        }
    }

    /// The field left the screen with a text that was refused. The row keeps it,
    /// here and at the next visit.
    func keepUnsavedProjects(of connection: WorkspaceCapabilityGroup.Connection, reason: String) {
        guard workspace.isLive, let text = state.refusedProjects[connection.id] else { return }
        rows.keepUnsaved(.init(text: text, reason: reason), of: connection.id, in: workspace.id)
    }

    func saveUnsavedProjects(of connection: WorkspaceCapabilityGroup.Connection, in group: WorkspaceCapabilityGroup) {
        guard workspace.isLive,
              let unsaved = rows.unsavedProjects(of: connection.id, in: workspace.id) else { return }
        if let reason = setProjects(unsaved.text, for: connection, of: group) {
            keepUnsavedProjects(of: connection, reason: reason)
        }
    }

    func discardUnsavedProjects(of connection: WorkspaceCapabilityGroup.Connection) {
        guard workspace.isLive else { return }
        rows.keepUnsaved(nil, of: connection.id, in: workspace.id)
    }

    func open(_ group: WorkspaceCapabilityGroup) {
        switch group.item.source {
        case .own(let kind, let id, _):
            let tab: ConfigureTab = switch kind {
            case .skill: .skills
            case .connector: .connectors
            case .tool: .tools
            }
            routes.editOwn(tab, id)
        case .package where group.item.obstacle == .missing || group.item.obstacle == .hidden:
            routes.manage()
        case .package:
            state.toggle(group.id)
        }
    }

    /// Whether a click on the row shows more under it. The others lead to a
    /// place where something is changed.
    static func opensInPlace(_ group: WorkspaceCapabilityGroup) -> Bool {
        guard case .package = group.item.source else { return false }
        return group.item.obstacle != .missing && group.item.obstacle != .hidden
    }

    func seeAll(_ group: WorkspaceCapabilityGroup, connection: WorkspaceCapabilityGroup.Connection? = nil) {
        if let connection {
            routes.openConnection(connection.id, group.id, workspace)
        } else {
            routes.openCapability(group.id, workspace)
        }
    }

    func addConnection(to group: WorkspaceCapabilityGroup) { routes.addConnection(group.id, workspace) }

    @discardableResult
    private func change(
        _ row: String, in group: WorkspaceCapabilityGroup, save: () throws -> Void
    ) -> WorkspaceCapabilityChanges.Outcome {
        change(row, in: group, press: press(), save: save)
    }

    @discardableResult
    private func change(
        _ row: String, in group: WorkspaceCapabilityGroup, press: TimeInterval?, save: () throws -> Void
    ) -> WorkspaceCapabilityChanges.Outcome {
        // A field that saves when it leaves the screen can come here just after
        // the workspace was archived. Its text waits under the row.
        guard workspace.isLive, !workspace.isArchived else { return .ignored }
        state.layout.keep(group)
        let outcome = state.changes.run(row, pressedAt: press, save: save) { rows.rebuild(for: workspace) }
        // This change waits now, or an earlier one is in its way.
        if case .failed = outcome { state.recovery.refresh() }
        return outcome
    }

    private func package(_ id: String) throws -> PluginPackage {
        guard let package = rows.package(id) ?? directory?.entry(id)?.package else { throw Gone() }
        return package
    }
}

extension WorkspaceCapabilityFacts {
    func connection(_ id: UUID) -> Connection? {
        items.lazy.flatMap(\.connections).first { $0.id == id }
    }
}
