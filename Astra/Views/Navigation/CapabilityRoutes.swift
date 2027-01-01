import Foundation
import Observation
import ASTRACore

/// Where "All capabilities" is: the list, or a page behind it.
enum CapabilityRoute: Hashable, Sendable {
    case list
    /// The ID of its package.
    case capability(String)
    /// The connection, and the package it belongs to.
    case connection(UUID, of: String)
    case newConnection(of: String)
    /// A new capability. With a server first, for someone who was given the
    /// address or the command of one.
    case new(startsWithServer: Bool)
    /// The change of one that the person made.
    case edit(String)
    /// What a file brings, before it is added.
    case file

    /// The package the page is about. Nil in the list, and for one that is not
    /// added yet.
    var packageID: String? {
        switch self {
        case .list, .new, .file: nil
        case .capability(let id), .connection(_, of: let id), .newConnection(of: let id), .edit(let id): id
        }
    }

    /// The page before it. ⌘[ and the names before the title go there.
    var parent: CapabilityRoute? {
        switch self {
        case .list: nil
        case .capability, .new, .file: .list
        case .connection(_, of: let id), .newConnection(of: let id), .edit(let id): .capability(id)
        }
    }

    /// The row that the workspace's page unfolds when the person goes back.
    var openedInWorkspace: String? {
        switch self {
        case .list, .new, .file: nil
        case .capability(let id), .newConnection(of: let id), .edit(let id): id
        case .connection(let id, of: _): id.uuidString
        }
    }
}

/// Something that did not work, for the top of the page.
struct CapabilityFailure: Equatable, Sendable {
    let message: String
    /// The change may be saved although it failed. The page then offers the
    /// recovery.
    var mayBeSaved = false
    /// It failed while its page closed, so nobody has seen it yet.
    var isLate = false
}

/// The editor, for what these pages do not cover. It opens for a workspace.
struct CapabilityEditorRequest: Identifiable, Equatable, Sendable {
    enum Subject: Equatable, Sendable {
        case capability(String)
        case connection(UUID)
    }

    let subject: Subject
    let workspace: UUID

    var id: String {
        switch subject {
        case .capability(let id): id
        case .connection(let id): id.uuidString
        }
    }

    /// The editor lists only the connections that its workspace knows. An
    /// archived one is the last choice.
    static func workspace(for connection: CapabilityConnection, preferred: UUID?) -> UUID? {
        let known = connection.onIn + connection.offIn
        if let preferred, known.contains(where: { $0.id == preferred }) { return preferred }
        return (known.first { !$0.isArchived } ?? known.first)?.id ?? preferred
    }
}

/// What the person did in "All capabilities". The row at the top of the window
/// and the page under it both read it, so the window owns it. No key is ever
/// here: a typed one stays in its field.
@MainActor
@Observable
final class CapabilityPagesState {
    /// The workspace the person came from. A page then offers the way back.
    struct Origin: Equatable, Sendable {
        let id: UUID
        let name: String
    }

    /// The row that the page of a workspace unfolds, for one visit of it.
    struct OpenedRow: Equatable, Sendable {
        let id: String
        let sectionRequest: Int
    }

    private(set) var route: CapabilityRoute = .list
    private(set) var origin: Origin?
    var text = ""
    /// Goes up each time the person asks for a page, also for the open one: it
    /// starts at its top, and an open question or key field closes.
    private(set) var visit = 0
    /// The last thing that failed. A move to another page clears it.
    var failure: CapabilityFailure?
    /// For the page of a workspace: what failed as the person went there. The
    /// other failures were on the page they left.
    var lateFailure: CapabilityFailure? { failure?.isLate == true ? failure : nil }
    /// A way to add a capability, while its panel is open.
    var addition: AllCapabilitiesAddition?
    /// A new version of an approved capability that waits for the person.
    var stagedReview: PluginStagedReview?
    /// What a file brings, until it is added or canceled.
    private(set) var file: CapabilityFilePreview?
    /// The preview that the person asked to add. The file is read once more
    /// before that.
    private(set) var addedFile: CapabilityFilePreview.ID?
    /// What the person just did, on the page it led to. The next move takes it
    /// away.
    private(set) var done: String?
    /// What is typed on the pages of a new capability and of a change, until it
    /// is saved or canceled: a look at another page does not lose it. Not
    /// observed, because a page makes its own while it is drawn.
    @ObservationIgnored private var forms: [CapabilityRoute: CapabilityNewModel] = [:]
    /// What is typed for a new connection, by the package it belongs to. Its page
    /// reads it while the person types.
    private var connectionForms: [String: ConnectionForm] = [:]
    var editor: CapabilityEditorRequest?
    private(set) var openedRow: OpenedRow?
    /// The capability whose page was open before the list: the list shows it.
    private(set) var returnedFrom: String?
    /// Whether the keyboard opened that page. It then goes on from there.
    private(set) var returnsToKeyboard = false
    /// A connection made a moment ago. The list does not have it yet, and its
    /// page checks it at once.
    private(set) var newConnection: UUID?
    /// The same for a capability.
    private(set) var newCapability: String?
    /// Goes up when the keyboard leaves the field for the list.
    private(set) var listFocusRequest = 0

    /// Every one that is in use, in all windows: quitting asks about the
    /// unsaved text in them.
    static var inUse: [CapabilityPagesState] { registry.allObjects }
    private static let registry = NSHashTable<CapabilityPagesState>.weakObjects()

    init() {
        // The table reads its older members while it adds one. Without its own
        // pool that keeps a closed one in memory until the turn ends.
        autoreleasepool { Self.registry.add(self) }
    }

    func open(_ route: CapabilityRoute = .list, from origin: Origin? = nil) {
        self.route = route
        self.origin = origin
        returnedFrom = nil
        returnsToKeyboard = false
        text = ""
        // A late one was on no page yet, unless the person comes from the page
        // of a workspace, which shows it too.
        if origin != nil || lateFailure == nil { failure = nil }
        startPage()
    }

    /// Moves inside the pages, and keeps the way back and what is in the field:
    /// the list comes back as the person left it.
    func show(_ route: CapabilityRoute, fromKeyboard: Bool = false) {
        returnedFrom = route == .list ? self.route.packageID : nil
        if self.route == .list { returnsToKeyboard = fromKeyboard }
        self.route = route
        failure = nil
        startPage()
    }

    /// The open page starts again: its connection may have changed in an editor.
    func startPage() {
        newConnection = nil
        newCapability = nil
        done = nil
        visit += 1
    }

    /// Shows a connection that was just made. Its form is done.
    func showNew(_ connection: UUID, of packageID: String) {
        connectionForms[packageID] = nil
        show(.connection(connection, of: packageID))
        newConnection = connection
    }

    /// Shows a capability that was just added, or the page of its first
    /// connection.
    func showNewCapability(_ id: String, connects: Bool = false, saying done: String? = nil) {
        show(connects ? .newConnection(of: id) : .capability(id))
        newCapability = id
        self.done = done
    }

    var isWaitingForNew: Bool { newConnection != nil || newCapability != nil }

    /// Its page is on screen, so the list has it. Or the list was read again
    /// and does not have it.
    func newArrived() {
        newConnection = nil
        newCapability = nil
    }

    // MARK: What is typed, and the file

    /// A way of the menu "Add".
    func add(_ way: AllCapabilitiesAddition) {
        switch way {
        case .create: show(.new(startsWithServer: false))
        case .server: show(.new(startsWithServer: true))
        case .file, .source: addition = way
        }
    }

    /// The form of a page, as the person left it. `package` is the one that they
    /// change.
    func form(
        at route: CapabilityRoute, editing package: PluginPackage? = nil, tools: CapabilityNewTools = CapabilityNewTools()
    ) -> CapabilityNewModel {
        if let kept = forms[route] { return kept }
        let form = if let package {
            CapabilityForm(editing: package)
        } else {
            CapabilityForm(startsWithServer: route == .new(startsWithServer: true))
        }
        let made = CapabilityNewModel(form, tools: tools)
        forms[route] = made
        return made
    }

    /// Whether the page of a change has something that only the person has. It
    /// stays so until they save or cancel, also when they take a word back.
    func holdsText(at route: CapabilityRoute) -> Bool {
        forms[route]?.isUnsaved ?? false
    }

    /// The person gives up what they typed.
    func cancelForm(at route: CapabilityRoute) {
        forgetForm(at: route)
        if self.route == route { goUp() }
    }

    /// It is saved, as the capability `id`. Someone who went to another page
    /// meanwhile stays there.
    func formSaved(at route: CapabilityRoute, as id: String) {
        let form = forms[route]?.form
        let connects = form?.connectsAnAccount == true
        let server = form?.need == .server ? form?.serverFinding?.server : nil
        let keys = CapabilityNewWords.keys(of: server.map { [$0] } ?? [])
        forgetForm(at: route)
        guard self.route == route else { return }
        if case .edit = route {
            show(.capability(id))
            done = CapabilityNewWords.saved
        } else {
            showNewCapability(id, connects: connects, saying: CapabilityNewWords.added(connects: connects, keys: keys))
        }
    }

    private func forgetForm(at route: CapabilityRoute) {
        forms[route]?.stop()
        forms[route] = nil
    }

    /// What the person typed for a new connection, without its keys. Nil until
    /// they begin.
    func connectionForm(of packageID: String) -> ConnectionForm? { connectionForms[packageID] }

    func setConnectionForm(_ form: ConnectionForm, of packageID: String) {
        if connectionForms[packageID] != form { connectionForms[packageID] = form }
    }

    func cancelConnection(of packageID: String) {
        connectionForms[packageID] = nil
        if route == .newConnection(of: packageID) { goUp() }
    }

    /// The forms with something in them that the person typed.
    var unsavedForms: [(route: CapabilityRoute, model: CapabilityNewModel)] {
        forms.filter { $0.value.isUnsaved }.map { (route: $0.key, model: $0.value) }
    }

    var unsavedConnections: [ConnectionForm] { connectionForms.values.filter(\.isUnsaved) }

    /// After the person said that it can go.
    func discardUnsavedText() {
        for route in forms.keys { forgetForm(at: route) }
        connectionForms = [:]
    }

    /// Opens what a file brings, for the person to read.
    func review(_ file: CapabilityFilePreview) {
        self.file = file
        addedFile = nil
        show(.file)
    }

    func cancelFile() {
        file = nil
        addedFile = nil
        if route == .file { goUp() }
    }

    /// False when it is being added already, or is not the open one any more.
    func startAdding(_ file: CapabilityFilePreview) -> Bool {
        guard self.file?.id == file.id, addedFile != file.id else { return false }
        addedFile = file.id
        return true
    }

    func stopAdding() { addedFile = nil }

    /// It is not what the person read, so they read it again before it is added.
    func reviewAgain(_ file: CapabilityFilePreview) {
        guard route == .file else {
            self.file = nil
            addedFile = nil
            failure = CapabilityFailure(message: CapabilityFileWords.notAdded(file.name), isLate: true)
            return
        }
        review(file)
        failure = CapabilityFailure(message: CapabilityFileWords.changed)
    }

    /// The file is added, as the capability `id`. The page of one that was here
    /// before says by itself what comes next.
    func fileAdded(as id: String) {
        let connects = file?.connectsAnAccount == true
        let isNew = file?.replaced == nil
        file = nil
        addedFile = nil
        guard route == .file else { return }
        showNewCapability(id, saying: isNew ? CapabilityNewWords.added(connects: connects) : nil)
    }

    // MARK: What went wrong

    /// A field could not save what was in it when its page closed.
    func failedLate(_ message: String, of field: String) {
        // One that may be saved is not called lost.
        let mayBeSaved = failure?.mayBeSaved == true && failure?.message == message
        failure = CapabilityFailure(
            message: mayBeSaved ? message : "\(field) was not saved. \(message)", mayBeSaved: mayBeSaved, isLate: true
        )
    }

    /// The failure is on screen.
    func failureAppeared() {
        if failure?.isLate == true { failure?.isLate = false }
    }

    @discardableResult
    func goUp() -> Bool {
        guard let parent = route.parent else { return false }
        show(parent)
        return true
    }

    /// A page whose capability or connection is gone goes to the one before it.
    func leave(_ gone: CapabilityRoute) {
        if case .capability(let id) = gone { connectionForms[id] = nil }
        if route == gone { goUp() }
    }

    /// The person goes to the page of a workspace, to this row.
    func openRow(_ id: String?, at sectionRequest: Int) {
        openedRow = id.map { OpenedRow(id: $0, sectionRequest: sectionRequest) }
    }

    /// Each request for a page counts up, so a later visit unfolds nothing.
    func openedRow(at sectionRequest: Int) -> String? {
        openedRow?.sectionRequest == sectionRequest ? openedRow?.id : nil
    }

    func focusList() { listFocusRequest += 1 }

    /// A renamed or deleted workspace: the way back says its name as it is now,
    /// or goes away.
    func refreshOrigin(_ name: (UUID) -> String?) {
        guard let current = origin else { return }
        let updated = name(current.id).map { Origin(id: current.id, name: $0) }
        if updated != current { origin = updated }
    }
}
