import SwiftUI
import ASTRACore
import ASTRAModels

/// One open document of a workspace, for its tab in the shelf.
///
/// It shows and changes the document with this ID, also while the session has
/// another one selected.
struct WorkspaceDocumentTab: View {
    @ObservedObject var session: ShelfMarkdownSession
    let documentID: String
    /// With it, the folder is named from the workspace folder it is in.
    var workspace: Workspace?

    var body: some View {
        Group {
            if let document = session.document(withID: documentID) {
                WorkspaceDocumentPane(session: session, document: document, place: .shelf, places: places)
                    // Another document starts in its own mode.
                    .id(documentID)
            } else {
                WorkspaceDocumentLoadingView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Stanford.workspaceShelfBackground)
    }

    private var places: WorkspaceFilesPlaces {
        guard let workspace, workspace.isLive else { return WorkspaceFilesPlaces(primaryPath: "", additionalPaths: []) }
        return WorkspaceFilesPlaces(of: workspace)
    }
}

/// How a document is shown. It belongs to the view: the text belongs to the
/// session.
struct WorkspaceDocumentMode: Equatable {
    var viewMode: ShelfTextViewMode
    var isEditing: Bool
    var wrapsLines = true
    var allowsLargePreview: Bool

    /// A document with unsaved text opens where the person was writing.
    init(for document: ShelfMarkdownDocument) {
        isEditing = document.isDirty && document.canBeSaved
        // As in `startEditing`: saving a large file must not take its editor away.
        allowsLargePreview = isEditing
        viewMode = document.kind.hasPreviewAndSource && !isEditing ? .preview : .source
    }

    mutating func startEditing() {
        allowsLargePreview = true
        viewMode = .source
        isEditing = true
    }

    mutating func stopEditing(_ kind: ShelfTextDocumentKind) {
        isEditing = false
        if kind.hasPreviewAndSource { viewMode = .preview }
    }

    /// The one button for the text: Save while something is unsaved, then Done.
    func action(for document: ShelfMarkdownDocument) -> WorkspaceDocumentAction? {
        guard document.canBeSaved else { return nil }
        if document.isDirty { return .save }
        return isEditing ? .done : nil
    }
}

enum WorkspaceDocumentAction: Equatable {
    case save
    case done

    var title: String { self == .save ? "Save" : "Done" }
}

/// A document under one line with its folder and its actions.
struct WorkspaceDocumentPane: View {
    /// Not observed here: whoever shows the pane observes it, and passes the
    /// document as it is now.
    let session: ShelfMarkdownSession
    let document: ShelfMarkdownDocument
    let place: WorkspaceFilesTreePlace
    let places: WorkspaceFilesPlaces
    /// Back to the tree, in a page too narrow for both.
    var onShowTree: (() -> Void)?

    @State private var mode: WorkspaceDocumentMode

    init(
        session: ShelfMarkdownSession, document: ShelfMarkdownDocument, place: WorkspaceFilesTreePlace,
        places: WorkspaceFilesPlaces, onShowTree: (() -> Void)? = nil
    ) {
        self.session = session
        self.document = document
        self.place = place
        self.places = places
        self.onShowTree = onShowTree
        _mode = State(initialValue: WorkspaceDocumentMode(for: document))
    }

    private var pausesLargePreview: Bool {
        document.pausesLargePreview(isAllowed: mode.allowsLargePreview)
    }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Divider()
            if document.isChangedOnDisk, document.isDirty {
                changedOnDisk
                Divider()
            }
            if let message = document.saveErrorMessage {
                saveError(message)
                Divider()
            }
            ShelfDocumentViewer(
                document: document,
                text: Binding(
                    get: { session.document(withID: document.id)?.content ?? document.content },
                    set: { session.updateContent($0, ofDocument: document.id) }
                ),
                viewMode: $mode.viewMode,
                isEditing: $mode.isEditing,
                wrapLines: mode.wrapsLines,
                pausesLargePreview: pausesLargePreview,
                actions: ShelfDocumentViewer.Actions(
                    retry: reload,
                    openExternal: { session.openExternal(documentID: document.id) },
                    revealInFinder: { session.revealInFinder(documentID: document.id) },
                    allowLargePreview: { mode.allowsLargePreview = true }
                )
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // A task can have written the file while something else was on screen.
        .task { await session.refreshDocument(document.id) }
    }

    // MARK: The line

    private var bar: some View {
        HStack(spacing: 8) {
            if let onShowTree {
                WorkspaceDocumentBarButton(symbolName: "chevron.left", help: "Show the files", action: onShowTree)
                    .padding(.leading, -8)
            }
            title
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                if document.kind.hasPreviewAndSource, document.errorMessage == nil, !pausesLargePreview {
                    ShelfDocumentModePicker(kind: document.kind, viewMode: $mode.viewMode)
                }
                if let action = mode.action(for: document) {
                    actionButton(action)
                } else if document.canBeSaved {
                    WorkspaceDocumentBarButton(symbolName: "pencil", help: "Edit") { mode.startEditing() }
                }
                WorkspaceDocumentBarButton(symbolName: "arrow.up.forward.app", help: "Open in Finder") {
                    session.revealInFinder(documentID: document.id)
                }
                optionsMenu
            }
            .layoutPriority(1)
        }
        .padding(.horizontal, 20)
        .frame(height: place == .page ? WorkspaceFilesLayout.pageBarHeight : WorkspaceFilesLayout.tabBarHeight)
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 1) {
            // The tab in the shelf already has the name.
            if place == .page {
                Text(document.title)
                    .font(Stanford.ui(14, weight: .semibold))
                    .foregroundStyle(Stanford.black)
            }
            WorkspaceDocumentFolderText(url: document.fileURL, places: places)
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .help(document.fileURL.path)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func actionButton(_ action: WorkspaceDocumentAction) -> some View {
        switch action {
        case .save:
            Button(action.title) { session.saveDocument(document.id) }
                .buttonStyle(CapabilityButtonStyle(look: .bordered))
                // The page has its own key: the shelf beside it can have a
                // button with this one too.
                .keyboardShortcut(place == .shelf ? KeyboardShortcut("s") : nil)
                .help("Save changes (⌘S)")
        case .done:
            Button(action.title) { mode.stopEditing(document.kind) }
                .buttonStyle(CapabilityButtonStyle(look: .bordered))
                .help("Stop editing")
        }
    }

    private var optionsMenu: some View {
        AppMenu(name: "Options for \(document.title)") {
            Button("Read the file again", systemImage: "arrow.clockwise", action: reload)
                .disabled(document.isDirty)
            if document.kind.isTextBacked {
                Button("Copy contents", systemImage: "doc.on.doc") {
                    session.copyContentToPasteboard(documentID: document.id)
                }
                .disabled(document.errorMessage != nil)
            }
            Button("Copy path", systemImage: "link") { WorkspaceFilesPasteboard.copy(document.fileURL.path) }
            MenuDivider()
            Button("Open in default app", systemImage: "arrow.up.right.square") {
                session.openExternal(documentID: document.id)
            }
            Button("Reveal in Finder", systemImage: "folder") {
                session.revealInFinder(documentID: document.id)
            }
            if document.kind.isTextBacked {
                MenuDivider()
                Toggle("Wrap lines", systemImage: "text.word.spacing", isOn: $mode.wrapsLines)
            }
        } label: {
            WorkspaceFilesMenuLabel()
        }
        .workspaceFilesMenu(help: "Options for \(document.title)")
    }

    /// The save wrote nothing. Both ways out lose one of the two texts.
    private var changedOnDisk: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                "This file changed on disk since you opened it. If you use the file on disk, your changes here are lost.",
                systemImage: "exclamationmark.triangle"
            )
            .font(Stanford.ui(13))
            .foregroundStyle(Stanford.black)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 16) {
                WorkspacePageVerb("Save anyway") { session.saveDocument(document.id, overwriting: true) }
                    .help("Replace the file on disk with your text")
                WorkspacePageVerb("Use the file on disk") { Task { await session.useFileOnDisk(document.id) } }
                    .help("Show the file as it is on disk. Your changes are lost.")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Stanford.statusWarn.opacity(Stanford.fillTint))
    }

    private func saveError(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(Stanford.ui(12))
            .foregroundStyle(Stanford.statusWarn)
            .lineLimit(2)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reload() {
        let url = document.fileURL
        Task { await session.loadInBackground(url) }
    }
}

/// A view of its own, so that it is not made again for every letter in the
/// editor: naming the folders asks the disk for each of them.
private struct WorkspaceDocumentFolderText: View {
    let url: URL
    let places: WorkspaceFilesPlaces

    var body: some View {
        Text(places.folderLabel(for: url))
            .font(Stanford.ui(12))
            .foregroundStyle(Stanford.textSecondary)
    }
}

private struct WorkspaceDocumentBarButton: View {
    let symbolName: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbolName)
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.textSecondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// While a file is read. Most are there at once, and a spinner that only
/// flashes says less than an empty page.
struct WorkspaceDocumentLoadingView: View {
    @State private var isSlow = false

    var body: some View {
        ZStack {
            if isSlow {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Opening the file")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { isSlow = true }
        }
    }
}
