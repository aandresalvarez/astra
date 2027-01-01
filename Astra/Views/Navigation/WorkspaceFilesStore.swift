import Foundation
import Observation

/// What the Files views of one window remember, for each workspace, while the
/// window is open. It is not shared between windows: each has its own open
/// documents.
@MainActor
@Observable
final class WorkspaceFilesStore {
    @ObservationIgnored private var states: [UUID: WorkspaceFilesState] = [:]

    init() {}

    /// Safe to call from a view's body: making one changes nothing that a view
    /// observes.
    func state(for workspaceID: UUID) -> WorkspaceFilesState {
        if let state = states[workspaceID] { return state }
        let state = WorkspaceFilesState()
        states[workspaceID] = state
        return state
    }
}

/// The open directories of a workspace, for its page and its shelf tab, and the
/// document of its Files page.
///
/// The page has a document of its own, because it stands beside a shelf that
/// can show another one. Only the choice is here. The document and its text
/// stay in the workspace's `ShelfMarkdownSession`, so a file that is open in
/// both places has one text and one unsaved state.
@MainActor
@Observable
final class WorkspaceFilesState {
    var openDirectoryIDs: Set<String> = []
    var closedFolderIDs: Set<String> = []
    /// The files of the open task by the request that changed them, and not by
    /// their folder.
    var listsTaskFilesByRequest = false
    var treeWidth: CGFloat = WorkspaceFilesLayout.treeWidth
    /// In a narrow page only one side fits, and this asks for the tree.
    var showsTreeWhenNarrow = false

    /// The document that the page shows.
    private(set) var documentID: String?
    /// The file that the tree marks. It is ahead of `documentID` while a file
    /// is read, so a click answers at once and the page does not go blank.
    private(set) var selectedPath: String?
    /// Whether the file that was chosen last is still being read.
    private(set) var isOpening = false

    @ObservationIgnored private var requestCount = 0

    func toggleDirectory(_ id: String) {
        if openDirectoryIDs.remove(id) == nil { openDirectoryIDs.insert(id) }
    }

    func toggleFolder(_ id: String) {
        if closedFolderIDs.remove(id) == nil { closedFolderIDs.insert(id) }
    }

    /// Shows a file on the page. The selection of the shelf stays.
    func open(_ url: URL, in session: ShelfMarkdownSession) async {
        let path = url.path
        requestCount += 1
        let request = requestCount
        showsTreeWhenNarrow = false
        selectedPath = path
        isOpening = true
        defer { if request == requestCount { isOpening = false } }
        // The file can be open with another path, when its folder has two.
        let id = await session.openDocumentID(of: url) ?? path
        guard selectedPath == path else { return }
        // An open document shows now, and is read again behind it: another
        // program can have changed the file.
        if session.document(withID: id) != nil { show(id, in: session) }
        await session.loadInBackground(URL(fileURLWithPath: id))
        guard selectedPath == path else {
            // Another file was chosen meanwhile, and nothing shows this one.
            if documentID != id { session.releaseBackgroundDocument(id) }
            return
        }
        if session.document(withID: id) != nil {
            show(id, in: session)
        } else if request == requestCount {
            selectedPath = documentID
        }
    }

    /// Call it when the open documents changed: closing one in the shelf also
    /// takes it off the page.
    func documentsChanged(in session: ShelfMarkdownSession) {
        guard let id = documentID, session.document(withID: id) == nil else { return }
        documentID = nil
        if !isOpening || selectedPath == id { selectedPath = nil }
    }

    private func show(_ id: String, in session: ShelfMarkdownSession) {
        guard documentID != id else { return }
        let previous = documentID
        documentID = id
        if let previous { session.releaseBackgroundDocument(previous) }
    }
}

enum WorkspaceFilesLayout {
    static let treeWidth: CGFloat = 242
    static let treeWidths: ClosedRange<CGFloat> = 200...420
    /// Below this the page shows the tree or the document, not both.
    static let minimumWidthForBoth: CGFloat = 520
    static let tabBarHeight: CGFloat = 40
    static let pageBarHeight: CGFloat = 56

    static func treeWidth(_ width: CGFloat, pageWidth: CGFloat) -> CGFloat {
        let widest = max(treeWidths.lowerBound, min(treeWidths.upperBound, pageWidth - 280))
        return min(max(width, treeWidths.lowerBound), widest)
    }
}
