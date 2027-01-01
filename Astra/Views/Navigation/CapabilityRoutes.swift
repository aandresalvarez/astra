import Foundation
import Observation

/// Where "All capabilities" is: the list, or a page behind it.
enum CapabilityRoute: Hashable, Sendable {
    case list
    /// The ID of its package.
    case capability(String)
    /// The connection, and the package it belongs to.
    case connection(UUID, of: String)
    case newConnection(of: String)

    /// The package the page is about. Nil in the list.
    var packageID: String? {
        switch self {
        case .list: nil
        case .capability(let id), .connection(_, of: let id), .newConnection(of: let id): id
        }
    }

    /// The page before it. ⌘[ and the names before the title go there.
    var parent: CapabilityRoute? {
        switch self {
        case .list: nil
        case .capability: .list
        case .connection(_, of: let id), .newConnection(of: let id): .capability(id)
        }
    }

    /// The row that the workspace's page unfolds when the person goes back.
    var openedInWorkspace: String? {
        switch self {
        case .list: nil
        case .capability(let id), .newConnection(of: let id): id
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

/// Today's editor, for what these pages do not cover. It opens for a workspace.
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
        visit += 1
    }

    /// Shows a connection that was just made.
    func showNew(_ connection: UUID, of packageID: String) {
        show(.connection(connection, of: packageID))
        newConnection = connection
    }

    /// Shows a capability that was just added.
    func showNewCapability(_ id: String) {
        show(.capability(id))
        newCapability = id
    }

    var isWaitingForNew: Bool { newConnection != nil || newCapability != nil }

    /// Its page is on screen, so the list has it. Or the list was read again
    /// and does not have it.
    func newArrived() {
        newConnection = nil
        newCapability = nil
    }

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
