import SwiftUI
import ASTRAModels

/// The Files page of a workspace: its folders on the left, one document on the
/// right, over the whole width.
struct WorkspaceFilesPage: View {
    let workspace: Workspace
    let session: ShelfMarkdownSession
    let files: WorkspaceFilesStore
    /// Goes up when a server was added or changed elsewhere.
    var serversReloadTrigger = 0
    var onAddServer: (() -> Void)?
    /// Opens a file where it belongs, such as HTML in the browser.
    var onOpenGeneratedFile: ((String) -> Void)?

    var body: some View {
        if workspace.isLive {
            let state = files.state(for: workspace.id)
            WorkspaceFilesPageContent(
                session: session,
                state: state,
                places: WorkspaceFilesPlaces(of: workspace),
                tree: WorkspaceFilesTreeView(
                    workspace: workspace,
                    state: state,
                    selectedPath: state.selectedPath,
                    serversReloadTrigger: serversReloadTrigger,
                    onAddServer: onAddServer,
                    onOpenGeneratedFile: onOpenGeneratedFile
                ) { url in
                    Task { await state.open(url, in: session) }
                }
            )
            .id(workspace.id)
        } else {
            Color.clear
        }
    }
}

/// The tree does not observe the session: it stands beside an editor, and would
/// be made again for every letter.
private struct WorkspaceFilesPageContent: View {
    let session: ShelfMarkdownSession
    let state: WorkspaceFilesState
    let places: WorkspaceFilesPlaces
    let tree: WorkspaceFilesTreeView

    @Environment(\.isCoveredByShelf) private var isCovered
    @State private var resizeStart: CGFloat?

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            if width >= WorkspaceFilesLayout.minimumWidthForBoth {
                HStack(spacing: 0) {
                    treeColumn.frame(width: WorkspaceFilesLayout.treeWidth(state.treeWidth, pageWidth: width))
                    resizeHandle(pageWidth: width)
                    document(onShowTree: nil)
                }
            } else if state.selectedPath == nil || state.showsTreeWhenNarrow {
                treeColumn
            } else {
                document { state.showsTreeWhenNarrow = true }
            }
        }
        // Tab would lead from the shelf into the find field under it.
        .disabled(isCovered)
        .background {
            // Asked when the key is pressed, so that this view does not have to
            // follow the text.
            WorkspaceFilesSaveKey(hasUnsavedText: { unsavedDocumentID != nil }) {
                if let unsavedDocumentID { session.saveDocument(unsavedDocumentID) }
            }
            .accessibilityHidden(true)
        }
    }

    private var unsavedDocumentID: String? {
        guard let document = state.documentID.flatMap(session.document(withID:)),
              document.canBeSaved, document.isDirty else { return nil }
        return document.id
    }

    private var treeColumn: some View {
        tree.background(Stanford.workspaceContent)
    }

    private func document(onShowTree: (() -> Void)?) -> some View {
        WorkspaceFilesPageDocument(session: session, state: state, places: places, onShowTree: onShowTree)
    }

    private func resizeHandle(pageWidth: CGFloat) -> some View {
        // One point in the layout; the handle draws the line and takes the
        // pointer a little over both sides.
        Stanford.workspaceContent
            .frame(width: 1)
            .overlay {
                FileNavigatorResizeHandle(
                    isResizing: resizeStart != nil,
                    onChanged: { translation in
                        let start = resizeStart
                            ?? WorkspaceFilesLayout.treeWidth(state.treeWidth, pageWidth: pageWidth)
                        if resizeStart == nil { resizeStart = start }
                        let new = WorkspaceFilesLayout.treeWidth(start + translation.width, pageWidth: pageWidth)
                        if state.treeWidth != new { state.treeWidth = new }
                    },
                    onEnded: { resizeStart = nil }
                )
            }
            .zIndex(1)
    }
}

private struct WorkspaceFilesPageDocument: View {
    @ObservedObject var session: ShelfMarkdownSession
    let state: WorkspaceFilesState
    let places: WorkspaceFilesPlaces
    let onShowTree: (() -> Void)?

    var body: some View {
        let document = state.documentID.flatMap(session.document(withID:))
        ZStack {
            if let document {
                WorkspaceDocumentPane(
                    session: session, document: document, place: .page, places: places, onShowTree: onShowTree
                )
                .id(document.id)
            } else if state.isOpening {
                WorkspaceDocumentLoadingView()
            } else {
                Text("Choose a file")
                    .font(Stanford.ui(14))
                    .foregroundStyle(Stanford.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Stanford.workspaceContent)
        // The shelf can have closed it, also while this page was not open.
        .onAppear { state.documentsChanged(in: session) }
        .onChange(of: document?.id) { state.documentsChanged(in: session) }
    }
}

/// The Files tab of the shelf: the tree alone. What a click opens is up to the
/// shelf.
struct WorkspaceFilesTab: View {
    let workspace: Workspace
    let task: AgentTask?
    let session: ShelfMarkdownSession
    let files: WorkspaceFilesStore
    var serversReloadTrigger = 0
    var onAddServer: (() -> Void)?
    var onOpenGeneratedFile: ((String) -> Void)?
    let onOpen: (URL) -> Void

    @State private var selectedPath: String?

    var body: some View {
        if workspace.isLive {
            WorkspaceFilesTreeView(
                workspace: workspace,
                task: task,
                state: files.state(for: workspace.id),
                selectedPath: selectedPath,
                place: .shelf,
                serversReloadTrigger: serversReloadTrigger,
                onAddServer: onAddServer,
                onOpenGeneratedFile: onOpenGeneratedFile,
                onOpen: onOpen
            )
            .background(Stanford.workspaceShelfBackground)
            // Only the selection, and not the text of every open document.
            .onReceive(session.$selectedDocumentID) { id in
                if selectedPath != id { selectedPath = id }
            }
        } else {
            Color.clear
        }
    }
}
