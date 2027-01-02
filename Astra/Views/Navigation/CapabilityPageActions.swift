import SwiftData
import SwiftUI
import ASTRACore
import ASTRAModels

/// What the pages can ask for. They change nothing themselves: each closure goes
/// to the owner of the capability, and gives back the sentence to show when it
/// failed. No sentence and no closure ever has a key in it, except the ones
/// that take it to the Keychain.
@MainActor
struct CapabilityPageActions {
    /// Where something can be turned on, in the order of the menus. No archived
    /// ones.
    var workspaces: [CapabilityWorkspaceRef] = []
    /// Where the person was before these pages.
    var currentWorkspace: UUID?

    var show: (CapabilityRoute) -> Void = { _ in }
    /// Opens the Capabilities page of a workspace, with one row open.
    var openWorkspace: (UUID, String?) -> Void = { _, _ in }
    /// The window with everything a capability has.
    var openAllSettings: (String) -> Void = { _ in }
    /// The editor of a connection.
    var openConnectionEditor: (UUID) -> Void = { _ in }

    /// A capability that needs no connection.
    var turnOn: (_ packageID: String, _ workspace: UUID) -> Void = { _, _ in }
    var update: (_ packageID: String) -> Void = { _ in }
    /// The workspaces to name in the question. Nil when it cannot be asked; the
    /// page then shows why.
    var askToRemove: (_ packageID: String) -> CapabilityRemoval? = { _ in nil }
    /// For both kinds of removal.
    var remove: (CapabilityRemoval) -> Void = { _ in }

    var askToRemoveConnection: (_ connection: UUID, _ packageID: String) -> CapabilityRemoval? = { _, _ in nil }
    var turnOnConnection: (_ connection: UUID, _ packageID: String, _ workspace: UUID) -> Void = { _, _, _ in }
    var addConnection: (_ draft: CapabilityConnectionDraft, _ packageID: String, _ component: String, _ workspace: UUID) -> String?
        = { _, _, _, _ in nil }
    var rename: (UUID, String) -> String? = { _, _ in nil }
    var setAddress: (UUID, String) -> String? = { _, _ in nil }
    /// Values by the name of their key. They go to the Keychain.
    var saveKeys: (UUID, [String: String]) -> String? = { _, _ in nil }
    var setSetting: (_ connection: UUID, _ key: String, _ value: String) -> String? = { _, _, _ in nil }
    var identifiers: (UUID) async -> CapabilityConnectionIdentifiers = { _ in .init() }
    /// Asks the service. The answer comes with the connection itself.
    var check: (UUID) async -> Void = { _ in }
    /// Asks what needs the person in every workspace in use, also in those that
    /// nobody opened yet: the list speaks for all of them.
    var checkWorkspaces: () async -> Void = {}

    /// What the page of a new capability asks a server, this Mac and an agent.
    var formTools = CapabilityNewTools()
    /// Adds or changes the capability of a form, and gives its ID. Nil when it
    /// failed; the page then says why.
    var save: (_ form: CapabilityForm, _ route: CapabilityRoute) async -> String? = { _, _ in nil }
    var addFile: (CapabilityFilePreview) -> Void = { _ in }

    /// The workspace that something starts in: the one the person came from,
    /// or the last one on screen. Each of them can be archived.
    func startWorkspace(from origin: UUID?) -> UUID? {
        let choices = Set(workspaces.map(\.id))
        return [origin, currentWorkspace].lazy.compactMap { $0 }.first(where: choices.contains) ?? workspaces.first?.id
    }
}

/// The question before a capability or a connection is removed. It keeps what
/// the person was told: the service refuses it when that is no longer true.
struct CapabilityRemoval: Equatable {
    enum Scope: Equatable {
        case capability(PluginRemovalScope)
        case connection(PluginAccountDeletionScope, of: String)
    }

    /// A capability that goes off with the connection, and where.
    struct TurnedOff: Equatable {
        let name: String
        let workspaces: [String]
    }

    let name: String
    let scope: Scope
    var hasKeys = true
    var turnsOff: [TurnedOff] = []
    /// They lose it too, so the question counts them and says which they are.
    var archived: Set<UUID> = []

    var workspaceNames: [String] {
        let places = switch scope {
        case .capability(let scope): scope.workspaces.map { ($0.id, $0.name) }
        case .connection(let scope, of: _): scope.workspaces.map { ($0.id, $0.name) }
        }
        return places.map { Workspace.nameInSentence($0.1, isArchived: archived.contains($0.0)) }
    }

    var question: String { "Remove \(name)\(isCapability ? " from ASTRA" : "")?" }

    /// Who loses it, what is deleted, and what is not.
    var effects: String {
        var parts: [String] = []
        if let places = Self.places(workspaceNames) {
            parts.append("\(places) \(workspaceNames.count == 1 ? "loses" : "lose") it.")
        }
        if isCapability {
            if !workspaceNames.isEmpty { parts.append("Its settings there are deleted.") }
            parts.append("Its connections and their keys stay.")
        } else {
            for capability in turnsOff {
                guard let places = Self.places(capability.workspaces) else { continue }
                parts.append("\(capability.name) is turned off in \(places), where no other connection of it is on.")
            }
            parts.append(hasKeys
                ? "Its keys are deleted from your Keychain, but they work at the service until you revoke them there."
                : "Its settings are deleted.")
        }
        // Accepted work keeps what it started with.
        parts.append("Tasks that already run may use it until they end.")
        return parts.joined(separator: " ")
    }

    private var isCapability: Bool { if case .capability = scope { true } else { false } }

    /// "Example site, Example reports and Example data". Nobody reads 25 names
    /// in a question, but the number must not hide that there are more.
    static func places(_ names: [String], limit: Int = 6) -> String? {
        guard let last = names.last else { return nil }
        let names = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if names.count == 1 { return last }
        if names.count <= limit {
            return names.dropLast().joined(separator: ", ") + " and " + (names.last ?? last)
        }
        let rest = names.count - limit
        return names.prefix(limit).joined(separator: ", ") + " and \(rest) more \(rest == 1 ? "workspace" : "workspaces")"
    }
}

/// A menu with workspaces, for "Turn on in…".
struct CapabilityTurnOnMenu<Label: View>: View {
    let workspaces: [CapabilityWorkspaceRef]
    let onChoose: (UUID) -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        // The caller gives it its look.
        AppMenu(name: "Turn on in") {
            MenuSection("Turn on in") {
                ForEach(workspaces) { workspace in
                    Button(workspace.name) { onChoose(workspace.id) }
                }
            }
        } label: { label() }
            .fixedSize()
            .disabled(workspaces.isEmpty)
    }
}

// MARK: - Live

extension CapabilityPageActions {
    /// The actions of the window. `workspaces` are those in use, and
    /// `workspace` finds one of them by its ID.
    static func live(
        state: CapabilityPagesState, directory: CapabilityDirectory, attention: CapabilityAttentionModel?,
        modelContext: ModelContext, workspaces: [CapabilityWorkspaceRef], currentWorkspace: UUID?,
        workspace: @escaping (UUID) -> Workspace?,
        openWorkspace: @escaping (UUID, String?) -> Void
    ) -> CapabilityPageActions {
        let service = CapabilityCatalogActionService()
        let work = CapabilityPageWork(state: state)
        var actions = CapabilityPageActions()
        actions.workspaces = workspaces
        actions.currentWorkspace = currentWorkspace
        actions.show = { state.show($0) }
        actions.openWorkspace = openWorkspace
        let editorWorkspace = { [actions] in actions.startWorkspace(from: state.origin?.id) }
        let archived = {
            Set(try modelContext.fetch(FetchDescriptor<Workspace>()).filter { $0.isLive && $0.isArchived }.map(\.id))
        }
        actions.openAllSettings = { packageID in
            guard let place = editorWorkspace() else { return }
            state.editor = CapabilityEditorRequest(subject: .capability(packageID), workspace: place)
        }
        actions.openConnectionEditor = { id in
            guard let connection = directory.connection(id),
                  let place = CapabilityEditorRequest.workspace(for: connection, preferred: editorWorkspace()) else { return }
            state.editor = CapabilityEditorRequest(subject: .connection(id), workspace: place)
        }

        actions.turnOn = { packageID, workspaceID in
            guard let entry = directory.entry(packageID), let target = workspace(workspaceID) else { return }
            let failed = work.onPage {
                try service.setCapability(entry.package, on: true, in: target, modelContext: modelContext)
            }
            if !failed, state.route == .list { state.show(.capability(packageID)) }
        }
        actions.update = { packageID in
            guard let entry = directory.entry(packageID) else { return }
            work.onPage { try service.update(entry.package, modelContext: modelContext) }
        }
        actions.askToRemove = { packageID in
            guard let entry = directory.entry(packageID) else { return nil }
            var removal: CapabilityRemoval?
            work.onPage {
                let scope = try PluginRemovalScope.capture(pluginID: packageID, modelContext: modelContext)
                removal = CapabilityRemoval(name: entry.name, scope: .capability(scope), archived: try archived())
            }
            return removal
        }
        actions.askToRemoveConnection = { id, packageID in
            guard let connection = directory.connection(id) else { return nil }
            var removal: CapabilityRemoval?
            work.onPage {
                let scope = try service.removalScope(of: id, modelContext: modelContext)
                let effects = try service.removalEffects(of: id, modelContext: modelContext)
                removal = CapabilityRemoval(
                    name: connection.name, scope: .connection(scope, of: packageID), hasKeys: effects.hasKeys,
                    turnsOff: effects.turnsOff.map { off in
                        .init(name: directory.entry(off.key)?.name ?? off.key, workspaces: off.value)
                    }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
                    archived: try archived()
                )
            }
            return removal
        }
        actions.remove = { removal in
            switch removal.scope {
            case .capability(let scope):
                guard let entry = directory.entry(scope.pluginID) else { return }
                let failed = work.onPage {
                    if entry.isInstalled {
                        try service.remove(entry.package, modelContext: modelContext, confirmedScope: scope)
                    } else {
                        try service.forgetMissing(pluginID: entry.id, modelContext: modelContext, confirmedScope: scope)
                    }
                }
                if !failed { state.leave(.capability(scope.pluginID)) }
            case .connection(let scope, of: let packageID):
                let failed = work.onPage {
                    try service.removeConnection(scope.accountID, confirmedScope: scope, modelContext: modelContext)
                }
                if !failed { state.leave(.connection(scope.accountID, of: packageID)) }
            }
        }

        actions.turnOnConnection = { connection, packageID, workspaceID in
            guard let entry = directory.entry(packageID), let target = workspace(workspaceID) else { return }
            work.onPage {
                try service.turnOnConnection(connection, of: entry.package, in: target, modelContext: modelContext)
            }
        }
        actions.addConnection = { draft, packageID, component, workspaceID in
            guard let entry = directory.entry(packageID), let target = workspace(workspaceID) else {
                return "This workspace is not here any more. Choose another one."
            }
            var made: UUID?
            let message = work.inPlace {
                made = try service.addConnection(
                    draft, of: entry.package, component: component, in: target, modelContext: modelContext
                )
            }
            if let made { state.showNew(made, of: packageID) }
            return message
        }
        actions.rename = { id, name in work.inPlace { try service.rename(id, to: name, modelContext: modelContext) } }
        actions.setAddress = { id, address in
            work.inPlace {
                try service.setAddress(ConnectionAddress.complete(address), of: id, modelContext: modelContext)
            }
        }
        actions.saveKeys = { id, values in
            work.inPlace { try service.saveKeys(values, of: id, modelContext: modelContext) }
        }
        actions.setSetting = { id, key, value in
            work.inPlace {
                try service.setConnectionSetting(value, forKey: key, of: id, modelContext: modelContext)
            }
        }
        actions.identifiers = { await service.identifiers(of: $0, modelContext: modelContext) }
        actions.check = { id in
            let answer = await service.askConnection(id, modelContext: modelContext)
            if let needsKey = answer.needsKey { attention?.connectionChecked(id, needsKey: needsKey) }
        }
        actions.checkWorkspaces = { await attention?.checkAll(workspaces.compactMap { workspace($0.id) }) }

        actions.formTools = .live
        actions.save = { form, route in
            var saved: String?
            await work.onForm(form, at: route) {
                // The definitions are files, so they are read off the main actor.
                // Also the hidden ones: their names and IDs are taken too.
                let installed = await Task.detached(priority: .userInitiated) {
                    CapabilityRuntimeResourceMatcher.packageDefinitions(library: CapabilityLibrary())
                }.value
                guard let home = editorWorkspace().flatMap(workspace) else { throw CapabilityPageProblem.noWorkspace }
                if form.isOutdated(by: installed), let name = form.editing?.name {
                    // The page can be behind what is on the disk. It then follows.
                    directory.reload()
                    throw CapabilityMakingError.changedMeanwhile(name)
                }
                let package = try form.package(installed: installed)
                let making = CapabilityMaking(modelContext: modelContext, service: service)
                if form.editing == nil {
                    saved = try await making.add(package, from: home)
                } else {
                    try await making.change(package, from: home)
                    saved = package.id
                }
            }
            return saved
        }
        actions.addFile = { file in
            Task {
                await work.onFile(file, read: { await file.readAgain() }) { file in
                    guard let home = editorWorkspace().flatMap(workspace) else { throw CapabilityPageProblem.noWorkspace }
                    let result = try service.importPlugin(
                        file.report, workspace: home, modelContext: modelContext, traceID: AuditTrace.make("capability-import")
                    )
                    state.fileAdded(as: result.package.id)
                    if result.staged { work.review(result.package.id, by: service) }
                }
            }
        }
        return actions
    }

    /// After that window or editor, where connections can change too.
    static func editorClosed(modelContext: ModelContext) {
        CapabilityCatalogActionService().editorClosed(modelContext: modelContext)
    }
}

/// What only a page can say about a change it asked for.
enum CapabilityPageProblem: LocalizedError {
    case noWorkspace

    var errorDescription: String? { "Add a workspace first." }
}

/// Runs a change, and says where its failure shows.
@MainActor
struct CapabilityPageWork {
    let state: CapabilityPagesState

    /// For a button or a menu: the page shows it. True when it failed.
    @discardableResult
    func onPage(_ change: () throws -> Void) -> Bool {
        state.failure = nil
        do {
            try change()
            return false
        } catch {
            state.failure = failure(of: error)
            return true
        }
    }

    /// For a field: it shows it, under what was typed. The page adds the
    /// recovery when the change may be saved all the same.
    func inPlace(_ change: () throws -> Void) -> String? {
        do {
            try change()
            return nil
        } catch {
            let failure = failure(of: error)
            if failure.mayBeSaved { state.failure = failure }
            return failure.message
        }
    }

    /// For a form, which takes a moment. Someone who went to another page
    /// meanwhile reads there which capability it is about.
    func onForm(_ form: CapabilityForm, at route: CapabilityRoute, _ change: () async throws -> Void) async {
        state.failure = nil
        do {
            try await change()
        } catch {
            var failure = failure(of: error)
            if state.route != route {
                failure = CapabilityFailure(
                    message: failure.mayBeSaved
                        ? failure.message : CapabilityNewWords.notSaved(form, because: failure.message),
                    mayBeSaved: failure.mayBeSaved
                )
            }
            // Nobody may be looking at these pages now.
            failure.isLate = true
            state.failure = failure
        }
    }

    /// For a file. Its page can be open for a long time, so it is read and
    /// checked again first, and added only as the person read it.
    func onFile(
        _ file: CapabilityFilePreview, read: () async -> CapabilityFilePreview, add: (CapabilityFilePreview) throws -> Void
    ) async {
        guard state.startAdding(file) else { return }
        state.failure = nil
        let now = await read()
        // The person canceled it, or opened another one.
        guard state.addedFile == file.id else { return }
        state.stopAdding()
        guard now.isSame(as: file) else { return state.reviewAgain(now) }
        onPage { try add(now) }
    }

    /// Asks about a new version of an approved capability.
    func review(_ id: String, by service: CapabilityCatalogActionService) {
        onPage { state.stagedReview = try service.reviewStaged(id: id) }
    }

    private func failure(of error: Error) -> CapabilityFailure {
        CapabilityFailure(
            message: CapabilityCatalogActionService.message(for: error),
            mayBeSaved: CapabilityCatalogActionService.mayBeSaved(error)
        )
    }
}
