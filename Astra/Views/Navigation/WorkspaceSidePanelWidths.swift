import SwiftUI
import ASTRAModels

/// The two panels at the right of a page or a conversation.
enum WorkspaceSidePanel: Equatable {
    case details
    case shelf
}

/// What the person wants at the right side, and how wide.
struct WorkspaceSidePanelRequest: Equatable {
    var wantsDetails = false
    var wantsShelf = false
    /// Decides which one shows when the window has no room for both.
    var lastOpened: WorkspaceSidePanel = .shelf
    /// Nil until there is a width to remember.
    var shelfWidth: CGFloat?
    /// A page in the browser needs a wide shelf, and people compare it with the
    /// conversation. The tab counts also while another one is selected: the
    /// width must not jump from tab to tab.
    var hasBrowserTab = false
    /// The preview of App Studio does not get narrower than this.
    var hasPreviewTab = false

    var shelfMinimum: CGFloat {
        hasPreviewTab ? WorkspaceSidePanelWidths.shelfMinimumWithPreview : WorkspaceSidePanelWidths.shelfMinimum
    }
}

/// How the detail column of the window is shared between the page or the
/// conversation, Details and the shelf.
///
/// The conversation gives way first, down to its minimum, then the shelf down to
/// its own. When that is not enough only the panel that was opened last shows,
/// and the other one comes back when there is room. A panel that is alone always
/// shows: a button that does nothing is worse than a narrow conversation.
struct WorkspaceSidePanelWidths: Equatable {
    var details: CGFloat = 0
    var shelf: CGFloat = 0

    static let detailsWidth = TaskDetailsColumn.width
    static let shelfMinimum: CGFloat = 360
    static let shelfMinimumWithPreview: CGFloat = 400
    static let shelfMaximum: CGFloat = 1_180
    static let conversationMinimum: CGFloat = 420
    static let conversationMinimumBesideBrowser: CGFloat = 520

    var total: CGFloat { details + shelf }
    var showsDetails: Bool { details > 0 }
    var showsShelf: Bool { shelf > 0 }

    static func resolve(available: CGFloat, request: WorkspaceSidePanelRequest) -> WorkspaceSidePanelWidths {
        guard available > 0 else { return WorkspaceSidePanelWidths() }
        let conversation = request.hasBrowserTab ? conversationMinimumBesideBrowser : conversationMinimum
        let wanted = request.shelfWidth ?? firstShelfWidth(available: available)
        switch (request.wantsDetails, request.wantsShelf) {
        case (false, false):
            return WorkspaceSidePanelWidths()
        case (true, false):
            return WorkspaceSidePanelWidths(details: detailsWidth)
        case (false, true):
            return WorkspaceSidePanelWidths(
                shelf: clampedShelf(wanted, minimum: request.shelfMinimum, room: available - conversation)
            )
        case (true, true):
            // Beside the browser the conversation also gives up its extra room
            // before a panel has to go.
            let room = available - detailsWidth
            guard room - conversationMinimum >= request.shelfMinimum else {
                return resolve(available: available, request: request.only(request.lastOpened))
            }
            return WorkspaceSidePanelWidths(
                details: detailsWidth,
                shelf: clampedShelf(wanted, minimum: request.shelfMinimum, room: room - conversation)
            )
        }
    }

    /// Before the person moves the edge of the shelf.
    static func firstShelfWidth(available: CGFloat) -> CGFloat {
        min(620, max(shelfMinimum, (available * 0.4).rounded()))
    }

    private static func clampedShelf(_ width: CGFloat, minimum: CGFloat, room: CGFloat) -> CGFloat {
        let wanted = width.isFinite ? width : minimum
        return min(max(wanted, minimum), min(shelfMaximum, max(minimum, room)))
    }
}

private extension WorkspaceSidePanelRequest {
    func only(_ panel: WorkspaceSidePanel) -> WorkspaceSidePanelRequest {
        var request = self
        request.wantsDetails = panel == .details
        request.wantsShelf = panel == .shelf
        return request
    }
}

/// Whether the panels take their width from what the page is offered. An
/// existing conversation keeps the whole width and reads the free part itself,
/// so its transcript is not laid out again when a panel comes or goes. Every
/// other page (a draft, the Studio, the pages of a workspace) needs the room
/// taken off for its controls, the composer among them.
enum WorkspaceSidePanelLayoutMode: Equatable {
    case detailOnly
    case dockedCanvas
    case compositedCanvas

    static func resolve(
        sidePanels: WorkspaceSidePanelWidths, detailPresentation: ContentDetailPresentation
    ) -> Self {
        guard sidePanels.total > 0 else { return .detailOnly }
        return detailPresentation == .existingTask ? .compositedCanvas : .dockedCanvas
    }

    func detailProposalWidth(availableWidth: CGFloat, panelWidth: CGFloat) -> CGFloat {
        self == .dockedCanvas ? max(0, availableWidth - panelWidth) : availableWidth
    }

    func detailUnobscuredWidth(availableWidth: CGFloat, panelWidth: CGFloat) -> CGFloat {
        self == .detailOnly ? availableWidth : max(0, availableWidth - panelWidth)
    }
}

/// The width of the shelf, for every workspace and every kind of tab.
@MainActor
final class WorkspaceShelfWidthStore: ObservableObject {
    static let defaultsKey = "astra.workspaceShelf.width.v1"

    @Published private(set) var width: CGFloat?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // The first time it takes the width that the person gave the browser or
        // the files before there was one shelf.
        width = [Self.defaultsKey, AppStorageKeys.browserShelfWidth, AppStorageKeys.markdownShelfWidth]
            .lazy.map { defaults.double(forKey: $0) }.first { $0 > 0 }.map { CGFloat($0) }
    }

    func setWidth(_ width: CGFloat) {
        guard width != self.width else { return }
        self.width = width
        defaults.set(Double(width), forKey: Self.defaultsKey)
    }
}

private struct WorkspaceSidePanelWidthsKey: EnvironmentKey {
    static let defaultValue = WorkspaceSidePanelWidths()
}

private struct IsCoveredByShelfKey: EnvironmentKey {
    static let defaultValue = false
}

extension View {
    /// For a part of a page that does not know the panels: it ends where they
    /// start.
    func keepsRoomForSidePanels() -> some View { modifier(WorkspaceSidePanelRoom()) }
}

private struct WorkspaceSidePanelRoom: ViewModifier {
    @Environment(\.workspaceSidePanelWidths) private var panels

    func body(content: Content) -> some View { content.padding(.trailing, panels.total) }
}

extension EnvironmentValues {
    /// How much of the detail column the panels at its right side take. Only the
    /// layout of the page and of the conversation reads it.
    var workspaceSidePanelWidths: WorkspaceSidePanelWidths {
        get { self[WorkspaceSidePanelWidthsKey.self] }
        set { self[WorkspaceSidePanelWidthsKey.self] = newValue }
    }

    /// The shelf has the whole window and this page is under it. It keeps its
    /// size and place there, so a page that takes keys by position asks here.
    var isCoveredByShelf: Bool {
        get { self[IsCoveredByShelfKey.self] }
        set { self[IsCoveredByShelfKey.self] = newValue }
    }
}

extension View {
    /// A key of something on the page. Nobody sees the page under a shelf that
    /// has the whole window, so Esc must not stop its task there, and ⌘Return
    /// must not send its message.
    func pageShortcut(_ key: KeyEquivalent, modifiers: EventModifiers = .command) -> some View {
        modifier(PageShortcut(shortcut: KeyboardShortcut(key, modifiers: modifiers)))
    }
}

private struct PageShortcut: ViewModifier {
    let shortcut: KeyboardShortcut
    @Environment(\.isCoveredByShelf) private var isCovered

    func body(content: Content) -> some View {
        content.keyboardShortcut(isCovered ? nil : shortcut)
    }
}
