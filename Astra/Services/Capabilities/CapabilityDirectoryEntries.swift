import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// A workspace, as a page names it. A list has those in use first, then the
/// archived ones.
struct CapabilityPlace: Identifiable, Hashable, Sendable {
    let id: UUID
    let name: String
    let tile: WorkspaceTileLook
    let isArchived: Bool

    init(id: UUID, name: String, tile: WorkspaceTileLook? = nil, isArchived: Bool = false) {
        self.id = id
        self.name = name
        self.tile = tile ?? WorkspaceTileLook(name: name, id: id)
        self.isArchived = isArchived
    }

    init(_ workspace: Workspace) {
        self.init(
            id: workspace.id, name: workspace.name, tile: WorkspaceTileLook(workspace), isArchived: workspace.isArchived
        )
    }
}

/// A workspace that knows a connection.
struct CapabilityConnectionPlace: Identifiable, Hashable, Sendable {
    let workspace: CapabilityPlace
    var isDefault = false
    /// The projects of this workspace; empty when it uses the connection's own.
    var projects = ""

    var id: UUID { workspace.id }
    var name: String { workspace.name }
    var isArchived: Bool { workspace.isArchived }
    var nameInSentence: String { Workspace.nameInSentence(name, isArchived: isArchived) }

    init(_ workspace: CapabilityPlace, isDefault: Bool = false, projects: String = "") {
        self.workspace = workspace
        self.isDefault = isDefault
        self.projects = projects
    }

    init(id: UUID, name: String, isDefault: Bool = false, projects: String = "") {
        self.init(CapabilityPlace(id: id, name: name), isDefault: isDefault, projects: projects)
    }
}

enum CapabilityNewVersion: Equatable, Sendable {
    /// Installed, and some workspace still has to accept it (Update).
    case installed
    /// The source it came from has it.
    case offered(String)
}

struct CapabilityConnection: Identifiable, Equatable, Sendable {
    let id: UUID
    let packageID: String
    let componentID: String
    var name: String
    var address: String
    /// Tasks of these workspaces get it.
    var onIn: [CapabilityConnectionPlace] = []
    /// These know it, and it is off there.
    var offIn: [CapabilityConnectionPlace] = []
    var takesProjects = false
    var projects = ""
    /// Its plain settings. A key is never one of them.
    var settings: [String: String] = [:]
    var canCheck = true
    var lastCheck: CapabilityConnectionCheck?
    /// Why no task gets it, whatever the check said.
    var obstacle: CapabilityConnectionObstacle?

    func isOn(in workspaceID: UUID) -> Bool { onIn.contains { $0.id == workspaceID } }
}

struct CapabilityEntry: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let detail: String
    let symbolName: String
    let package: PluginPackage
    /// "ASTRA", the name of the source it came from, or its author.
    var source: String
    var version: String
    var newVersion: CapabilityNewVersion?
    /// What "New connection" can make.
    var kinds: [CapabilityConnectionKind] = []
    var connections: [CapabilityConnection] = []
    var onIn: [CapabilityPlace] = []
    /// False when this Mac has no definition of it any more.
    var isInstalled = true
    var canRemove = false
    /// Whether "Edit" can change it (`CapabilityForm.canEdit`). One that a
    /// source installed is changed in its source.
    var canEdit = false
    /// The names of its skills, tools and MCP servers.
    var includes: [String] = []

    var takesConnections: Bool { !kinds.isEmpty }
    /// On, or with a connection, in some workspace, also in an archived one: it
    /// keeps its setup. The others are "More to add".
    var isYours: Bool { !onIn.isEmpty || !connections.isEmpty }
}

/// What is read from files: away from the main actor.
struct CapabilityDirectoryCatalog: Sendable {
    var packages: [PluginPackage] = []
    /// Package ID → the source it came from.
    var sources: [String: String] = [:]
    /// Package ID → the version its source has and this Mac does not.
    var offers: [String: String] = [:]

    static func read(library: CapabilityLibrary, sourceStore: PluginSourceStore) -> CapabilityDirectoryCatalog {
        let packages = CapabilityRuntimeResourceMatcher.packageDefinitions(library: library)
        let listings = ((try? sourceStore.sources()) ?? []).map {
            PluginSourceCatalog.listing(for: $0, store: sourceStore, installed: packages)
        }
        let provenance = sourceStore.provenance()
        // Hashed here and remembered, so the main actor only compares.
        for package in packages { _ = PluginDefinitionDigest.content(of: package) }
        var catalog = CapabilityDirectoryCatalog(packages: packages)
        for package in packages {
            if let own = listings.first(where: { PluginSourceCatalog.isOwnCopy(package, of: $0.source, provenance: provenance) }) {
                catalog.sources[package.id] = own.source.shownName
            }
            switch PluginSourceCatalog.update(for: package, in: listings, provenance: provenance) {
            case .newer(let offered), .changed(let offered): catalog.offers[package.id] = offered.package?.version
            case nil: break
            }
        }
        return catalog
    }
}

/// Puts the definitions and the saved model together. It reads every
/// workspace, activation and account once, however many rows a page has.
enum CapabilityDirectoryBuilder {
    @MainActor
    static func entries(
        _ catalog: CapabilityDirectoryCatalog, checks: [UUID: CapabilityConnectionCheck], modelContext: ModelContext
    ) throws -> [CapabilityEntry] {
        let accounts = try modelContext.fetch(FetchDescriptor<Connector>()).filter { !$0.isDeleted }
        let uses = try modelContext.fetch(FetchDescriptor<Workspace>()).filter { !$0.isDeleted }.map(Use.init).sorted {
            if $0.place.isArchived != $1.place.isArchived { return $1.place.isArchived }
            return ($0.place.name.localizedLowercase, $0.place.id.uuidString)
                < ($1.place.name.localizedLowercase, $1.place.id.uuidString)
        }
        let packages = Dictionary(catalog.packages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var connections: [String: [CapabilityConnection]] = [:]
        for account in accounts {
            // The capability it was made for, and any other that uses it.
            var components: [String: String] = [:]
            for use in uses { components.merge(use.components[account.id] ?? [:]) { first, _ in first } }
            if let origin = account.originPackageID, components[origin] == nil { components[origin] = account.originComponentID ?? "" }
            for (packageID, componentID) in components {
                connections[packageID, default: []].append(
                    connection(account, packageID: packageID, componentID: componentID, uses: uses, check: checks[account.id],
                        definitions: catalog.packages))
            }
        }
        let used = Set(uses.flatMap(\.enabled)).union(connections.keys)
        let missing = used.subtracting(packages.keys).filter { !isSynthetic($0) }.map(withoutDefinition)
        let shown = packages.values.filter { package in
            !isSynthetic(package.id) && (package.governance.visibility != .hidden || used.contains(package.id))
        }
        return (shown.map { ($0, true) } + missing.map { ($0, false) }).map { package, isInstalled in
            entry(package, isInstalled: isInstalled, catalog: catalog, connections: connections[package.id] ?? [], uses: uses)
        }.sorted { ($0.name.localizedLowercase, $0.id) < ($1.name.localizedLowercase, $1.id) }
    }

    /// One workspace, read once.
    @MainActor
    private struct Use {
        let place: CapabilityPlace
        let enabled: Set<String>
        let awaiting: [String: PluginActivation]
        /// Account → plugin → component.
        let components: [UUID: [String: String]]
        let known: Set<UUID>
        let on: Set<UUID>
        let defaults: Set<UUID>
        let activations: [PluginActivation]

        init(_ workspace: Workspace) {
            place = CapabilityPlace(workspace)
            let state = WorkspaceCapabilityActivation.state(of: workspace)
            enabled = Set(state.capabilityIDs)
            activations = WorkspaceCapabilityActivation.activations(of: workspace)
            awaiting = Dictionary(activations.filter(\.isEnabled).map { ($0.pluginID, $0) }, uniquingKeysWith: { first, _ in first })
            var components: [UUID: [String: String]] = [:]
            for activation in activations {
                for binding in activation.bindings where !binding.isDeleted {
                    guard let account = binding.account else { continue }
                    components[account.id, default: [:]][activation.pluginID] = binding.componentID
                }
            }
            self.components = components
            known = Set(components.keys)
                .union(state.globalConnectorIDs.compactMap(UUID.init(uuidString:)))
                .union(workspace.connectors.map(\.id))
            on = ConnectionSwitch.onAccountIDs(in: workspace)
            defaults = ConnectionSwitch.defaultAccountIDs(in: workspace)
        }

        func place(of account: UUID) -> CapabilityConnectionPlace {
            let projects = activations.lazy.map { ConnectionSwitch.projects(of: account, on: $0) }.first { !$0.isEmpty }
            return CapabilityConnectionPlace(place, isDefault: defaults.contains(account), projects: projects ?? "")
        }
    }

    @MainActor
    private static func connection(
        _ account: Connector, packageID: String, componentID: String, uses: [Use], check: CapabilityConnectionCheck?,
        definitions: [PluginPackage]
    ) -> CapabilityConnection {
        let projectsKey = ConnectionSwitch.projectsKey(forService: account.serviceType)
        let knowing = uses.filter { $0.known.contains(account.id) }
        let settings = CapabilityConnectionFields.plainSettingKeys(of: account, definitions: definitions).map { ($0, account.configValue($0)) }
        return CapabilityConnection(
            id: account.id, packageID: packageID, componentID: componentID, name: account.name, address: account.baseURL,
            onIn: knowing.filter { $0.on.contains(account.id) }.map { $0.place(of: account.id) },
            offIn: knowing.filter { !$0.on.contains(account.id) }.map { $0.place(of: account.id) },
            takesProjects: projectsKey.map { key in settings.contains { $0.0 == key } } ?? false,
            projects: projectsKey.flatMap { key in settings.first { $0.0 == key }?.1 } ?? "",
            settings: Dictionary(settings, uniquingKeysWith: { first, _ in first }),
            canCheck: CapabilityConnectionChecker.canCheck(serviceType: account.serviceType, address: account.baseURL),
            lastCheck: check,
            obstacle: .of(account, componentID: componentID, package: definitions.first { $0.id == packageID })
        )
    }

    @MainActor
    private static func entry(
        _ package: PluginPackage, isInstalled: Bool, catalog: CapabilityDirectoryCatalog, connections: [CapabilityConnection], uses: [Use]
    ) -> CapabilityEntry {
        let isShipped = CapabilityLibrary.trustedBuiltInPackageIDs.contains(package.id)
        // An archived workspace asks for nothing: it can accept the version
        // after a restore.
        let awaits = isInstalled && uses.contains { use in
            !use.place.isArchived
                && (use.awaiting[package.id].map { PluginRuntimeProjection.awaitsUpdate($0, to: package) } ?? false)
        }
        return CapabilityEntry(
            id: package.id, name: package.name, detail: package.description, symbolName: package.icon, package: package,
            source: isShipped ? "ASTRA" : catalog.sources[package.id] ?? package.author,
            version: package.version,
            newVersion: awaits ? .installed : catalog.offers[package.id].map(CapabilityNewVersion.offered),
            kinds: CapabilityConnectionFields.kinds(of: package),
            connections: connections.sorted { ($0.name.localizedLowercase, $0.id.uuidString) < ($1.name.localizedLowercase, $1.id.uuidString) },
            onIn: uses.filter { $0.enabled.contains(package.id) }.map(\.place),
            isInstalled: isInstalled, canRemove: !isShipped,
            canEdit: isInstalled && catalog.sources[package.id] == nil && CapabilityForm.canEdit(package),
            includes: package.skills.map(\.name) + package.localTools.map(\.name) + package.mcpServers.map(\.displayName)
        )
    }

    /// `skill.<id>` stands for a skill a person made; it is no capability.
    private static func isSynthetic(_ packageID: String) -> Bool { packageID.hasPrefix("skill.") }

    /// A capability some workspace still uses and this Mac has no file of.
    private static func withoutDefinition(_ packageID: String) -> PluginPackage {
        PluginsSurfacePresentation.missingInput(pluginID: packageID, isEnabled: false).package
    }
}
