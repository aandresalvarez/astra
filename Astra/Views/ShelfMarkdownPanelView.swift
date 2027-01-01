import AppKit
import SwiftUI
import ASTRAModels
import ASTRAPersistence
import ASTRACore

enum ShelfTabStripPolicy {
    /// Every open file gets a tab with its own close button - even a lone
    /// file - so the toolbar's corner X keeps a single meaning (dismiss the
    /// shelf) and the last file is never left without a close affordance.
    static func showsTabStrip(openDocumentCount: Int) -> Bool {
        openDocumentCount > 0
    }
}

enum ShelfFileAutoOpenPolicy {
    static func shouldAutoOpen(
        hasFile: Bool,
        isLoadingDocument: Bool,
        snapshotSource: ShelfFileIndexSnapshotSource
    ) -> Bool {
        !hasFile && !isLoadingDocument && snapshotSource == .fresh
    }
}

enum ShelfFileSelectionAlignment {
    static func scope(
        for path: String,
        roots: [WorkspaceFileRoot],
        currentScope: ShelfFileNavigatorScope,
        hasTask: Bool
    ) -> ShelfFileNavigatorScope? {
        guard let root = roots.first(where: { WorkspaceFileIndexService.isPath(path, inside: $0) }) else {
            return nil
        }
        switch root.kind {
        case .primary, .additional:
            return currentScope == .task ? .workspace : currentScope
        case .taskFolder, .input:
            return currentScope == .workspace && hasTask ? .task : currentScope
        }
    }
}

struct ShelfMarkdownPanelView: View {
    private static let visibleNodeBatchLimit = 180

    @ObservedObject var session: ShelfMarkdownSession
    @ObservedObject var fileIndex: ShelfFileIndexController
    @Binding var isPinnedToTask: Bool
    var workspace: Workspace?
    var task: AgentTask?
    var onOpenGeneratedFile: ((String) -> Void)?
    var responsivenessScope: UUID?
    @AppStorage(AppStorageKeys.markdownShelfShowHiddenPaths) private var showHiddenWorkspacePaths = false
    @AppStorage(AppStorageKeys.markdownShelfFileNavigatorPinned) private var isFileNavigatorPinned = false
    @State private var fileNavigatorOrganization = ShelfFileNavigatorOrganization.stored
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var historyAttachments: (scope: TaskAttachmentHistoryScope, paths: [String])?
    @State private var viewMode: ShelfTextViewMode = .preview
    @State private var isEditing = false
    @State private var wrapLines = true
    @State private var fileNavigatorScope: ShelfFileNavigatorScope = .task
    @State private var fileSearchText = ""
    /// Debounced mirror of `fileSearchText` that actually drives filtering, so a
    /// keystroke doesn't re-filter the (up to ~5,000 node) tree on every key.
    /// See the UI responsiveness audit (Cluster 3).
    @State private var appliedFileSearchText = ""
    @State private var expandedRootIDs: Set<String> = []
    @State private var expandedDirectoryIDs: Set<String> = []
    @State private var documentLoadTask: Task<Void, Never>?
    @State private var isFileNavigatorPresented = false
    @State private var fileNavigatorWidth: CGFloat = ShelfWidthMetrics.filesNavigatorDefaultWidth
    @State private var fileNavigatorResizeStartWidth: CGFloat = ShelfWidthMetrics.filesNavigatorDefaultWidth
    @State private var isResizingFileNavigator = false
    @State private var largePreviewDocumentIDs: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            fileWorkspace
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .id(ObjectIdentifier(session))
        .onAppear {
            if let responsivenessScope {
                FilesShelfResponsivenessTelemetry.ensureStarted(
                    taskID: task?.id,
                    workspaceID: (task?.workspace ?? workspace)?.id,
                    scope: responsivenessScope
                )
            }
            normalizeViewMode()
            normalizeFileNavigatorScope()
            let hasDiscoveredFileNavigator = ShelfFileNavigatorDiscoveryStore.hasDiscovered()
            isFileNavigatorPresented = ShelfFileNavigatorInitialPresentationPolicy.shouldPresent(
                isPinned: isFileNavigatorPinned,
                hasSelectedFile: session.hasFile,
                hasDiscoveredBrowser: hasDiscoveredFileNavigator
            )
            ShelfFileNavigatorDiscoveryStore.markDiscovered()
            refreshFileIndex(reason: "appear")
        }
        .onDisappear {
            fileIndex.cancel(responsivenessScope: responsivenessScope)
            documentLoadTask?.cancel()
            session.cancelPendingDocumentLoad()
        }
        .task(id: responsivenessScope) {
            await Task.yield()
            if let responsivenessScope {
                FilesShelfResponsivenessTelemetry.chromeReady(scope: responsivenessScope)
            }
        }
        .shelfAttachmentHistory(task: task) { scope, paths in
            historyAttachments = scope.map { ($0, paths) }
        }
        .task(id: fileSearchText) {
            // Apply clears immediately; debounce non-empty queries so typing
            // doesn't re-filter the whole tree on every keystroke. `.task(id:)`
            // cancels the prior wait when the text changes again.
            if !fileSearchText.isEmpty {
                try? await Task.sleep(nanoseconds: 180_000_000)
                if Task.isCancelled { return }
            }
            appliedFileSearchText = fileSearchText
            await fileIndex.applySearchText(fileSearchText)
        }
        .onChange(of: session.selectedDocumentID) {
            isEditing = false
            normalizeViewMode()
            alignFileNavigatorWithSelectedDocument()
        }
        .onChange(of: fileScopeSignature) {
            normalizeFileNavigatorScope()
            refreshFileIndex(reason: "context_change")
        }
        .onChange(of: showHiddenWorkspacePaths) {
            refreshFileIndex(force: true, reason: "hidden_paths_change")
        }
        .onChange(of: fileNavigatorScope) {
            refreshFileIndex(reason: "scope_change")
        }
        .onChange(of: fileIndex.revision) {
            resetFileNavigatorExpansion()
            alignFileNavigatorWithSelectedDocument()
            autoOpenFirstFileIfNeeded(nodes: scopedFileNodes)
        }
        .onExitCommand {
            guard isFileNavigatorPresented, !isFileNavigatorPinned else { return }
            withAnimation(fileNavigatorAnimation) {
                isFileNavigatorPresented = false
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            browseFilesButton

            toolbarDocumentCluster

            Spacer(minLength: 0)

            toolbarActions
        }
        .frame(height: ShelfChrome.toolbarHeight)
        .padding(.horizontal, ShelfChrome.barHorizontalPadding)
    }

    private var browseFilesButton: some View {
        Button {
            withAnimation(fileNavigatorAnimation) {
                isFileNavigatorPresented.toggle()
            }
        } label: {
            HStack(spacing: 7) {
                Label("Browse files", systemImage: "folder")

                Image(systemName: isFileNavigatorPresented ? "chevron.up" : "chevron.down")
                    .font(Stanford.ui(9, weight: .semibold))
            }
        }
        .buttonStyle(BrowseFilesToolbarButtonStyle(isActive: isFileNavigatorPresented))
        .help(isFileNavigatorPresented ? "Hide file browser" : "Browse files")
        .accessibilityLabel(isFileNavigatorPresented ? "Hide file browser" : "Browse files")
        .accessibilityIdentifier("FilesShelfBrowseButton")
    }

    private var toolbarDocumentCluster: some View {
        HStack(spacing: 10) {
            if session.hasFile {
                toolbarFileContext
            }

            if let kind = session.selectedDocumentKind, kind.hasPreviewAndSource {
                ShelfDocumentModePicker(kind: kind, viewMode: $viewMode)
            }
        }
        .layoutPriority(1)
    }

    private var toolbarFileContext: some View {
        HStack(spacing: 7) {
            Image(systemName: session.selectedDocumentKind?.systemImage ?? "folder")
                .font(Stanford.ui(12, weight: .semibold))
                .foregroundStyle(session.hasFile ? Stanford.lagunita : .secondary)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(session.selectedDocument?.title ?? "Files")
                        .font(Stanford.caption(12).weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if session.isSelectedDocumentDirty {
                        Circle()
                            .fill(Stanford.cardinalRed)
                            .frame(width: 5, height: 5)
                            .help("Unsaved changes")
                    }
                }

                if let subtitle = toolbarFileSubtitle {
                    Text(subtitle)
                        .font(Stanford.caption(10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .frame(minWidth: 100, idealWidth: 190, maxWidth: 240, alignment: .leading)
        .help(session.displayPath.isEmpty ? "Files shelf" : session.displayPath)
    }

    private var toolbarFileSubtitle: String? {
        guard let fileURL = session.fileURL else { return nil }
        let parent = fileURL.deletingLastPathComponent().path
        guard !parent.isEmpty else { return nil }
        if let root = fileIndex.roots.first(where: { WorkspaceFileIndexService.isPath(fileURL.path, inside: $0) }) {
            let relativeParent = relativePath(for: parent, rootPath: root.path)
            return relativeParent.isEmpty ? root.title : "\(root.title) / \(relativeParent)"
        }
        return parent
    }

    @ViewBuilder
    private var toolbarActions: some View {
        HStack(spacing: 6) {
            if session.canSaveSelectedDocument {
                Button {
                    if isEditing {
                        isEditing = false
                    } else {
                        allowLargePreviewForSelectedDocument()
                        viewMode = .source
                        isEditing = true
                    }
                } label: {
                    Image(systemName: isEditing ? "checkmark" : "pencil")
                }
                .buttonStyle(ShelfToolbarButtonStyle())
                .help(isEditing ? "Done editing" : "Edit file")
            }

            if shouldShowSaveButton {
                Button {
                    session.saveSelectedDocument()
                } label: {
                    Image(systemName: "square.and.arrow.down")
                }
                .buttonStyle(ShelfToolbarButtonStyle())
                .disabled(!session.isSelectedDocumentDirty)
                .keyboardShortcut("s", modifiers: .command)
                .help(session.isSelectedDocumentDirty ? "Save changes" : "No changes to save")
            }

            overflowMenu
        }
    }

    private var viewerPane: some View {
        VStack(spacing: 0) {
            if ShelfTabStripPolicy.showsTabStrip(openDocumentCount: session.documents.count) {
                tabStrip
                Divider()
            }
            documentBody
            if let document = session.selectedDocument {
                Divider()
                ShelfDocumentStatusBar(
                    document: document,
                    isEditing: isEditing,
                    pausesLargePreview: shouldGateLargePreview(document)
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var fileWorkspace: some View {
        GeometryReader { proxy in
            let layout = ShelfFileNavigatorLayout.resolve(
                isPresented: isFileNavigatorPresented,
                isPinned: isFileNavigatorPinned,
                availableWidth: proxy.size.width,
                navigatorWidth: fileNavigatorWidth,
                hasPreviewContent: session.hasFile || session.isLoadingDocument || session.errorMessage != nil
            )

            switch layout {
            case .hidden:
                viewerPane
            case .navigatorOnly:
                fileNavigator
            case .floating:
                ZStack(alignment: .leading) {
                    viewerPane

                    Color.black.opacity(0.025)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(fileNavigatorAnimation) {
                                isFileNavigatorPresented = false
                            }
                        }
                        .accessibilityHidden(true)

                    HStack(spacing: 0) {
                        fileNavigator
                            .frame(width: ShelfFileNavigatorResizePolicy.displayedWidth(
                                layout: layout,
                                navigatorWidth: fileNavigatorWidth,
                                availableWidth: proxy.size.width,
                                reservesResizeHandle: isFileNavigatorPinned
                            ))

                        if ShelfFileNavigatorResizePolicy.showsResizeHandle(
                            layout: layout,
                            isPinned: isFileNavigatorPinned
                        ) {
                            FileNavigatorResizeHandle(
                                isResizing: isResizingFileNavigator,
                                onChanged: { translation in
                                    resizeFloatingFileNavigator(
                                        translation,
                                        availableWidth: proxy.size.width
                                    )
                                },
                                onEnded: finishResizingFileNavigator
                            )
                        }
                    }
                        .background(ShelfChrome.floatingSurface)
                        .shadow(color: Color.black.opacity(0.14), radius: 14, x: 3, y: 0)
                        .transition(fileNavigatorTransition)
                        .zIndex(1)
                }
            case .docked:
                HStack(spacing: 0) {
                    fileNavigator
                        .frame(width: fileNavigatorWidth)

                    FileNavigatorResizeHandle(
                        isResizing: isResizingFileNavigator,
                        onChanged: resizeFileNavigator,
                        onEnded: finishResizingFileNavigator
                    )

                    viewerPane
                }
            }
        }
    }

    private var fileNavigatorTransition: AnyTransition {
        reduceMotion ? .identity : .move(edge: .leading).combined(with: .opacity)
    }

    private var fileNavigator: some View {
        VStack(spacing: 0) {
            ShelfFileNavigatorHeader(
                searchText: $fileSearchText,
                scope: $fileNavigatorScope,
                organization: $fileNavigatorOrganization,
                isPinned: $isFileNavigatorPinned,
                effectiveScope: effectiveFileNavigatorScope,
                showsScopePicker: shouldShowScopePicker,
                isScanning: fileIndex.isScanning,
                onRefresh: { refreshFileIndex(force: true, reason: "manual_refresh") }
            )

            Divider()

            if let task, fileNavigatorOrganization == .turns {
                fileNavigatorListSurface {
                    ShelfFileTurnsView(
                        task: task,
                        searchText: appliedFileSearchText,
                        selectedPath: session.fileURL?.path,
                        onOpen: openTurnFile,
                        onOpenGeneratedFile: onOpenGeneratedFile,
                        refreshToken: fileIndex.revision,
                        showsHiddenPaths: showHiddenWorkspacePaths
                    )
                    .id(task.id)
                }
            } else {
                fileNavigatorContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var fileNavigatorContent: some View {
        fileNavigatorListSurface {
            switch fileNavigatorContentPresentation {
            case .noWorkspacePaths:
                fileNavigatorEmptyState(
                    title: "No workspace paths",
                    message: "Configure a workspace folder to browse files.",
                    systemImage: "folder.badge.questionmark"
                )
            case .scanning:
                fileNavigatorScanningState
            case .emptyScope:
                VStack(spacing: 0) {
                    fileNavigatorEmptyState(
                        title: emptyScopeTitle,
                        message: emptyScopeMessage,
                        systemImage: "folder"
                    )

                    if effectiveFileNavigatorScope == .task, workspace != nil {
                        Button {
                            fileNavigatorScope = .workspace
                        } label: {
                            Label("Browse workspace files", systemImage: "folder")
                        }
                        .buttonStyle(BrowseFilesToolbarButtonStyle())
                        .padding(.horizontal, 12)
                        .padding(.bottom, 12)
                        .accessibilityIdentifier("FilesShelfBrowseWorkspaceButton")
                    }
                }
            case .populatedList:
                if isSearchingFiles {
                    searchResultsSection
                } else {
                    ShelfOpenDocumentsSection(session: session, onSelect: selectOpenDocument)

                    if effectiveFileNavigatorScope == .task {
                        taskScopeFileSections
                    } else {
                        ForEach(visibleFileRoots) { root in
                            fileRootSection(root)
                        }
                    }
                }

                if fileIndex.isTruncated {
                    Label("Scanned first \(fileIndex.nodes.count) items", systemImage: "exclamationmark.triangle")
                        .font(Stanford.caption(11))
                        .foregroundStyle(Stanford.poppy)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                }

                ForEach(fileIndex.errors, id: \.self) { error in
                    Label(error.message, systemImage: "exclamationmark.triangle")
                        .font(Stanford.caption(11))
                        .foregroundStyle(Stanford.poppy)
                        .lineLimit(2)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .help(error.path)
                }
            }
        }
    }

    private var taskScopeFileSections: some View {
        let generatedRoots = visibleFileRoots.filter { rootProvenance($0) == .taskGenerated }
        return VStack(alignment: .leading, spacing: 0) {
            taskFileGroupSection(
                title: "Task Files",
                roots: generatedRoots.filter { !isTaskOutputRoot($0) }
            )
            taskFileGroupSection(
                title: "Task Output",
                roots: generatedRoots.filter(isTaskOutputRoot)
            )
            taskFileGroupSection(
                title: ShelfFileProvenance.userProvided.groupTitle,
                roots: visibleFileRoots.filter { rootProvenance($0) == .userProvided }
            )
        }
    }

    @ViewBuilder
    private func taskFileGroupSection(title: String, roots: [WorkspaceFileRoot]) -> some View {
        if !roots.isEmpty {
            HStack(spacing: 6) {
                Text(title)
                    .font(Stanford.caption(11).weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)

                Spacer(minLength: 0)

                Text(rootCountLabel(roots.reduce(0) { $0 + filteredNodes(for: $1).filter { !$0.isDirectory }.count }))
                    .font(Stanford.caption(10).weight(.medium))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            .padding(.bottom, 4)

            ForEach(roots) { root in
                fileRootSection(root)
            }
        }
    }

    private var fileNavigatorContentPresentation: ShelfFileNavigatorContentPresentation {
        let scope = effectiveFileNavigatorScope
        return ShelfFileNavigatorContentPresentation.resolve(
            hasConfiguredRoots: ShelfFileNavigatorRootAvailability.hasConfiguredRoots(
                allRootCount: fileIndex.allRoots.count, scopedRootCount: fileIndex.roots.count,
                scope: scope
            ),
            hasVisibleFileRoots: !visibleFileRoots.isEmpty,
            isSearchingFiles: isSearchingFiles,
            isScanningFiles: fileIndex.isScanning
        )
    }

    private func fileNavigatorListSurface<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                content()
            }
            .padding(.vertical, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fileNavigatorEmptyState(
        title: String,
        message: String,
        systemImage: String
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: systemImage)
                .font(Stanford.ui(12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(Stanford.caption(12).weight(.semibold))
                    .foregroundStyle(.secondary)

                Text(message)
                    .font(Stanford.caption(11))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }

    private var fileNavigatorScanningState: some View {
        HStack(alignment: .top, spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .frame(width: 16, height: 16)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                Text(scanningScopeTitle)
                    .font(Stanford.caption(12).weight(.semibold))
                    .foregroundStyle(.secondary)

                Text(scanningScopeMessage)
                    .font(Stanford.caption(11))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }

    private var searchResultsSection: some View {
        let results = fileSearchResults
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Search Results")
                    .font(Stanford.caption(11).weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)

                Spacer(minLength: 0)

                Text("\(results.count)")
                    .font(Stanford.caption(10).weight(.medium))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)

            if results.isEmpty {
                Text("No matches")
                    .font(Stanford.caption(11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
            } else {
                ForEach(results.prefix(80)) { node in
                    searchResultRow(node)
                }

                if results.count > 80 {
                    Text("\(results.count - 80) more matches")
                        .font(Stanford.caption(10))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                }
            }
        }
    }

    @ViewBuilder
    private func fileRootSection(_ root: WorkspaceFileRoot) -> some View {
        let rootNodes = filteredNodes(for: root)
        let isExpanded = expandedRootIDs.contains(root.id)

        if let node = flattenedFileNode(for: root, rootNodes: rootNodes) {
            fileNodeRow(node, displayDepth: 0)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    toggleRoot(root)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(Stanford.ui(9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)

                        Image(systemName: root.isDirectory ? (root.kind == .taskFolder ? "tray.full" : "folder") : "doc.text")
                            .font(Stanford.ui(12, weight: .semibold))
                            .foregroundStyle(Stanford.lagunita)
                            .frame(width: 16)

                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 5) {
                                Text(fileRootTitle(root))
                                    .font(Stanford.caption(12).weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                if root.isGitRepository {
                                    Image(systemName: "arrow.triangle.branch")
                                        .font(Stanford.ui(9, weight: .semibold))
                                        .foregroundStyle(Stanford.lagunita)
                                        .help("Git repository")
                                }
                            }

                            if !root.subtitle.isEmpty {
                                Text(root.subtitle)
                                    .font(Stanford.caption(9))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }

                        Spacer(minLength: 0)

                        if !rootNodes.isEmpty {
                            Text(rootCountLabel(rootNodes.count))
                                .font(Stanford.caption(10).weight(.medium))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(root.path)
                .contextMenu {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(root.path, forType: .string)
                    } label: {
                        Label("Copy Path", systemImage: "doc.on.doc")
                    }

                    Button {
                        let url = URL(fileURLWithPath: root.path, isDirectory: root.isDirectory)
                        if root.isDirectory {
                            NSWorkspace.shared.open(url)
                        } else {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    } label: {
                        Label(root.isDirectory ? "Open in Finder" : "Reveal in Finder", systemImage: "folder")
                    }
                }

                if isExpanded {
                    let displayedNodes = visibleNodes(in: rootNodes)
                    if displayedNodes.isEmpty {
                        Text("No visible files in expanded folders")
                            .font(Stanford.caption(11))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 38)
                            .padding(.vertical, 7)
                    } else {
                        ForEach(displayedNodes.prefix(Self.visibleNodeBatchLimit)) { node in
                            fileNodeRow(node)
                        }

                        if displayedNodes.count > Self.visibleNodeBatchLimit {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Showing first \(Self.visibleNodeBatchLimit) visible items")
                                    .font(Stanford.caption(11).weight(.medium))
                                    .foregroundStyle(.secondary)
                                Text("Search or expand a narrower folder to continue browsing this path.")
                                    .font(Stanford.caption(10))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.leading, 38)
                            .padding(.trailing, 12)
                            .padding(.vertical, 7)
                        }
                    }
                }
            }
        }
    }

    private func fileNodeRow(_ node: WorkspaceFileNode, displayDepth: Int? = nil) -> some View {
        let isSelected = session.fileURL?.path == node.path
        let directoryID = directoryExpansionID(node)
        let isExpanded = expandedDirectoryIDs.contains(directoryID)
        let rowDepth = displayDepth ?? node.depth

        return Button {
            if node.isDirectory {
                toggleDirectory(node)
            } else {
                openFileNode(node)
            }
        } label: {
            HStack(spacing: 7) {
                if node.isDirectory {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(Stanford.ui(9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                } else {
                    Color.clear
                        .frame(width: 12, height: 12)
                }

                Image(systemName: fileNodeIcon(node))
                    .font(Stanford.ui(12, weight: .medium))
                    .foregroundStyle(node.isDirectory ? Stanford.lagunita : fileNodeColor(node))
                    .frame(width: 16)

                Text(node.name)
                    .font(Stanford.caption(12).weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Stanford.lagunita : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 0)
            }
            .padding(.leading, CGFloat(rowDepth) * 12 + 10)
            .padding(.trailing, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(isSelected ? Stanford.lagunita.opacity(Stanford.fillTint) : Color.clear)
        }
        .buttonStyle(.plain)
        .help(node.path)
        .contextMenu {
            if !node.isDirectory {
                Button {
                    openFileNode(node)
                } label: {
                    Label("Open in Files", systemImage: "doc.text")
                }
            }

            if let destination = node.destination,
               destination != .files,
               onOpenGeneratedFile != nil {
                Button {
                    onOpenGeneratedFile?(node.path)
                } label: {
                    Label(destination.title, systemImage: destination.systemImage)
                }
            }

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(node.path, forType: .string)
            } label: {
                Label("Copy Path", systemImage: "doc.on.doc")
            }

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: node.path)])
            } label: {
                Label("Reveal in Finder", systemImage: "folder")
            }

            Button {
                NSWorkspace.shared.open(URL(fileURLWithPath: node.path))
            } label: {
                Label("Open in Default App", systemImage: "arrow.up.right.square")
            }
        }
    }

    private func searchResultRow(_ node: WorkspaceFileNode) -> some View {
        let isSelected = session.fileURL?.path == node.path

        return Button {
            openFileNode(node)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: fileNodeIcon(node))
                    .font(Stanford.ui(13, weight: .medium))
                    .foregroundStyle(fileNodeColor(node))
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 2) {
                    Text(node.name)
                        .font(Stanford.caption(12).weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Stanford.lagunita : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(searchResultDetailLabel(for: node))
                        .font(Stanford.caption(10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 0)

                let size = ShelfDocumentFacts.sizeLabel(node.size)
                if !size.isEmpty {
                    Text(size)
                        .font(Stanford.caption(9))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(isSelected ? Stanford.lagunita.opacity(Stanford.fillTint) : Color.clear)
        }
        .buttonStyle(.plain)
        .help(node.path)
        .contextMenu {
            Button {
                openFileNode(node)
            } label: {
                Label("Open in Files", systemImage: "doc.text")
            }

            if let destination = node.destination,
               destination != .files,
               onOpenGeneratedFile != nil {
                Button {
                    onOpenGeneratedFile?(node.path)
                } label: {
                    Label(destination.title, systemImage: destination.systemImage)
                }
            }

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(node.path, forType: .string)
            } label: {
                Label("Copy Path", systemImage: "doc.on.doc")
            }

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: node.path)])
            } label: {
                Label("Reveal in Finder", systemImage: "folder")
            }

            Button {
                NSWorkspace.shared.open(URL(fileURLWithPath: node.path))
            } label: {
                Label("Open in Default App", systemImage: "arrow.up.right.square")
            }
        }
    }

    private var fileScopeSignature: String {
        let workspacePart = [
            workspace?.id.uuidString ?? "no-workspace",
            workspace?.primaryPath ?? "",
            workspace?.additionalPaths.joined(separator: "|") ?? ""
        ].joined(separator: "|")

        let taskPart: String
        if let task {
            taskPart = [
                TaskAttachmentHistoryScope(task: task).signature,
                task.inputs.joined(separator: "|"),
                currentHistoryAttachmentPaths.joined(separator: "|"),
                TaskWorkspaceAccess(task: task).taskFolder
            ].joined(separator: "|")
        } else {
            taskPart = "no-task"
        }

        return workspacePart + "::" + taskPart
    }

    private var normalizedFileSearchText: String {
        appliedFileSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var isSearchingFiles: Bool {
        !normalizedFileSearchText.isEmpty
    }

    private var effectiveFileNavigatorScope: ShelfFileNavigatorScope {
        if task == nil && fileNavigatorScope == .task {
            return .workspace
        }
        return fileNavigatorScope
    }

    private var shouldShowScopePicker: Bool {
        task != nil
    }

    private var scopedFileRoots: [WorkspaceFileRoot] {
        fileIndex.roots
    }

    private var visibleFileRoots: [WorkspaceFileRoot] {
        scopedFileRoots.filter { root in
            !filteredNodes(for: root).isEmpty
        }
    }

    private var scopedFileNodes: [WorkspaceFileNode] {
        fileIndex.nodes
    }

    private var emptyScopeTitle: String {
        switch effectiveFileNavigatorScope {
        case .task:
            "No task files"
        case .workspace:
            "No workspace files"
        case .all:
            "No files"
        }
    }

    private var emptyScopeMessage: String {
        switch effectiveFileNavigatorScope {
        case .task:
            "Generated files and task inputs will appear here."
        case .workspace:
            "Switch to All or use search if this workspace only has hidden or filtered paths."
        case .all:
            "No visible files were found in the configured paths."
        }
    }

    private var scanningScopeTitle: String {
        switch effectiveFileNavigatorScope {
        case .task:
            "Scanning task files"
        case .workspace:
            "Scanning workspace files"
        case .all:
            "Scanning files"
        }
    }

    private var scanningScopeMessage: String {
        switch effectiveFileNavigatorScope {
        case .task:
            "Looking for generated files and task inputs."
        case .workspace:
            "Looking for visible files in this workspace."
        case .all:
            "Looking through the configured file paths."
        }
    }

    private var fileSearchResults: [WorkspaceFileNode] {
        guard isSearchingFiles else { return [] }
        return scopedFileRoots.flatMap(fileIndex.nodes(for:)).filter { !$0.isDirectory }
    }

    private func searchResultPathLabel(for node: WorkspaceFileNode) -> String {
        let rootTitle = fileIndex.roots.first(where: { $0.id == node.rootID })?.title ?? "Workspace"
        let parent = node.parentRelativePath
        return parent.isEmpty ? rootTitle : "\(rootTitle) / \(parent)"
    }

    private func searchResultDetailLabel(for node: WorkspaceFileNode) -> String {
        guard let provenance = fileNodeProvenance(node) else {
            return searchResultPathLabel(for: node)
        }
        return "\(provenance.label) · \(searchResultPathLabel(for: node))"
    }

    private func refreshFileIndex(force: Bool = false, reason: String = "menu_refresh") {
        // The task's history scan runs off the main actor; its roots replace these.
        let roots = orderedFileRoots(WorkspaceFileIndexService.roots(workspace: workspace, task: task, legacyOutputFolders: []))
        let completingRoots: (@MainActor () async -> [WorkspaceFileRoot]?)? = task.map { [workspace] task in {
            await TaskRelatedOutputFoldersReader.shelfRoots(workspace: workspace, task: task).map(orderedFileRoots)
        } }
        expandedRootIDs = []
        fileIndex.refresh(
            allRoots: roots,
            completingRoots: completingRoots,
            additionalInputPaths: currentHistoryAttachmentPaths,
            scope: effectiveFileNavigatorScope,
            includeHidden: showHiddenWorkspacePaths,
            force: force,
            reason: reason,
            taskID: task?.id,
            responsivenessScope: responsivenessScope
        )
    }

    private var currentHistoryAttachmentPaths: [String] {
        historyAttachments?.scope == task.map(TaskAttachmentHistoryScope.init) ? (historyAttachments?.paths ?? []) : []
    }

    private func normalizeFileNavigatorScope() {
        if task == nil {
            fileNavigatorScope = .workspace
        }
    }

    private func resetFileNavigatorExpansion() {
        expandedRootIDs = []
        expandedDirectoryIDs = []

        guard let fileURL = session.fileURL,
              let root = scopedFileRoots.first(where: { WorkspaceFileIndexService.isPath(fileURL.path, inside: $0) }) else {
            return
        }
        expandedRootIDs.insert(root.id)
        expandFileNavigator(to: fileURL.path, isFile: true)
    }

    private func alignFileNavigatorWithSelectedDocument() {
        guard let fileURL = session.fileURL else { return }
        let path = fileURL.standardizedFileURL.path
        if let alignedScope = ShelfFileSelectionAlignment.scope(
            for: path,
            roots: fileIndex.allRoots,
            currentScope: fileNavigatorScope,
            hasTask: task != nil
        ), alignedScope != fileNavigatorScope {
            fileNavigatorScope = alignedScope
        }
        expandFileNavigator(to: path, isFile: true)
    }

    private func rootCountLabel(_ count: Int) -> String {
        count >= 5_000 ? "5,000+" : "\(count)"
    }

    private func orderedFileRoots(_ roots: [WorkspaceFileRoot]) -> [WorkspaceFileRoot] {
        guard task != nil else { return roots }
        return roots.enumerated().sorted { lhs, rhs in
            let lhsPriority = fileRootPriority(lhs.element.kind)
            let rhsPriority = fileRootPriority(rhs.element.kind)
            if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private func fileRootPriority(_ kind: WorkspaceFileRoot.Kind) -> Int {
        switch kind {
        case .taskFolder:
            0
        case .input:
            1
        case .primary:
            2
        case .additional:
            3
        }
    }

    private var currentTaskOutputFolderNames: Set<String> {
        ShelfFileProvenanceResolver.currentTaskOutputFolderNames(for: task)
    }

    private func rootProvenance(_ root: WorkspaceFileRoot) -> ShelfFileProvenance {
        ShelfFileProvenanceResolver.provenance(
            for: root,
            currentTaskOutputFolderNames: currentTaskOutputFolderNames
        )
    }

    private func isTaskOutputRoot(_ root: WorkspaceFileRoot) -> Bool {
        guard root.kind == .taskFolder, let task else { return false }
        let taskFolder = URL(fileURLWithPath: TaskWorkspaceAccess(task: task).taskFolder)
            .standardizedFileURL.path
        return URL(fileURLWithPath: root.path).standardizedFileURL.path != taskFolder
    }

    private func fileRootTitle(_ root: WorkspaceFileRoot) -> String {
        guard root.kind == .taskFolder else { return root.title }
        guard isTaskOutputRoot(root) else { return "Working files" }

        let folderName = URL(fileURLWithPath: root.path).lastPathComponent
        return currentTaskOutputFolderNames.contains(folderName) ? "Current result" : "Related result"
    }

    private func fileNodeProvenance(_ node: WorkspaceFileNode) -> ShelfFileProvenance? {
        guard let root = fileIndex.roots.first(where: { $0.id == node.rootID }) else {
            return nil
        }
        return ShelfFileProvenanceResolver.provenance(
            for: root,
            node: node,
            currentTaskOutputFolderNames: currentTaskOutputFolderNames
        )
    }

    private func autoOpenFirstFileIfNeeded(nodes: [WorkspaceFileNode]) {
        guard ShelfFileAutoOpenPolicy.shouldAutoOpen(
            hasFile: session.hasFile,
            isLoadingDocument: session.isLoadingDocument,
            snapshotSource: fileIndex.snapshotSource
        ),
              let node = nodes.first(where: { !$0.isDirectory }) else {
            return
        }
        startDocumentLoad(URL(fileURLWithPath: node.path), automatically: true)
    }

    private func flattenedFileNode(
        for root: WorkspaceFileRoot,
        rootNodes: [WorkspaceFileNode]
    ) -> WorkspaceFileNode? {
        guard !isSearchingFiles else { return nil }
        let fileNodes = rootNodes.filter { !$0.isDirectory }
        guard fileNodes.count == 1,
              rootNodes.allSatisfy({ !$0.isDirectory }) else {
            return nil
        }
        return fileNodes.first
    }

    private func filteredNodes(for root: WorkspaceFileRoot) -> [WorkspaceFileNode] {
        fileIndex.nodes(for: root)
    }

    private func visibleNodes(in nodes: [WorkspaceFileNode]) -> [WorkspaceFileNode] {
        guard !isSearchingFiles else {
            return nodes
        }

        return nodes.filter { node in
            visibleByExpansion(node)
        }
    }

    private func visibleByExpansion(_ node: WorkspaceFileNode) -> Bool {
        let parts = node.relativePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count > 1 else { return true }

        var current = ""
        for part in parts.dropLast() {
            current = current.isEmpty ? part : "\(current)/\(part)"
            guard expandedDirectoryIDs.contains(directoryExpansionID(rootID: node.rootID, relativePath: current)) else {
                return false
            }
        }
        return true
    }

    private func toggleRoot(_ root: WorkspaceFileRoot) {
        if expandedRootIDs.contains(root.id) {
            expandedRootIDs.remove(root.id)
        } else {
            expandedRootIDs.insert(root.id)
        }
    }

    private func toggleDirectory(_ node: WorkspaceFileNode) {
        let id = directoryExpansionID(node)
        if expandedDirectoryIDs.contains(id) {
            expandedDirectoryIDs.remove(id)
        } else {
            expandedDirectoryIDs.insert(id)
        }
    }

    private func openFileNode(_ node: WorkspaceFileNode) {
        guard !node.isDirectory else { return }
        startDocumentLoad(URL(fileURLWithPath: node.path), automatically: false)
        finishFileSelection()
    }

    private func openTurnFile(_ path: String) {
        startDocumentLoad(URL(fileURLWithPath: path), automatically: false)
        finishFileSelection()
    }

    private func startDocumentLoad(_ url: URL, automatically: Bool) {
        documentLoadTask?.cancel()
        let request = session.prepareLoad(url, automatically: automatically)
        documentLoadTask = Task {
            let loaded = await session.load(request)
            guard loaded, !Task.isCancelled else { return }
            expandFileNavigator(to: url.path, isFile: true)
        }
    }

    private func selectOpenDocument(_ documentID: String) {
        session.selectDocument(documentID)
        finishFileSelection()
    }

    private func finishFileSelection() {
        withAnimation(fileNavigatorAnimation) {
            isFileNavigatorPresented = ShelfFileNavigatorSelectionPolicy
                .isPresentedAfterSelectingFile(isPinned: isFileNavigatorPinned)
        }
    }

    private func resizeFileNavigator(_ translation: CGSize) {
        if !isResizingFileNavigator {
            fileNavigatorResizeStartWidth = fileNavigatorWidth
            isResizingFileNavigator = true
        }

        fileNavigatorWidth = clampedFileNavigatorWidth(fileNavigatorResizeStartWidth + translation.width)
    }

    private func resizeFloatingFileNavigator(_ translation: CGSize, availableWidth: CGFloat) {
        if !isResizingFileNavigator {
            fileNavigatorResizeStartWidth = ShelfFileNavigatorResizePolicy.displayedWidth(
                layout: .floating,
                navigatorWidth: fileNavigatorWidth,
                availableWidth: availableWidth,
                reservesResizeHandle: true
            )
            isResizingFileNavigator = true
        }

        fileNavigatorWidth = clampedFileNavigatorWidth(fileNavigatorResizeStartWidth + translation.width)
    }

    private func finishResizingFileNavigator() {
        fileNavigatorWidth = clampedFileNavigatorWidth(fileNavigatorWidth)
        fileNavigatorResizeStartWidth = fileNavigatorWidth
        isResizingFileNavigator = false
    }

    private func clampedFileNavigatorWidth(_ width: CGFloat) -> CGFloat {
        min(420, max(220, width))
    }

    private func directoryExpansionID(_ node: WorkspaceFileNode) -> String {
        directoryExpansionID(rootID: node.rootID, relativePath: node.relativePath)
    }

    private func directoryExpansionID(rootID: String, relativePath: String) -> String {
        "\(rootID):\(relativePath)"
    }

    private func fileNodeIcon(_ node: WorkspaceFileNode) -> String {
        if node.isDirectory {
            return "folder"
        }
        return node.destination?.systemImage ?? Formatters.fileIcon(for: node.path)
    }

    private func fileNodeColor(_ node: WorkspaceFileNode) -> Color {
        switch node.destination {
        case .browser?:
            Stanford.sky
        case .query?:
            Stanford.paloAltoGreen
        case .files?:
            Stanford.lagunita
        case nil:
            .secondary
        }
    }

    private var tabStrip: some View {
        ShelfTabStrip {
            ForEach(session.documents) { document in
                ShelfDocumentTab(
                    title: document.title,
                    systemImage: document.kind.systemImage,
                    help: document.fileURL.path,
                    isSelected: session.selectedDocumentID == document.id,
                    isDirty: document.isDirty,
                    onSelect: { session.selectDocument(document.id) },
                    onClose: { session.closeDocument(document.id) }
                )
            }
        }
    }

    private var fileNavigatorAnimation: Animation? {
        AstraMotion.disclosure(reduceMotion: reduceMotion)
    }

    private func expandFileNavigator(to path: String, isFile: Bool) {
        let targetPath = isFile ? (path as NSString).deletingLastPathComponent : path
        guard let root = fileIndex.roots.first(where: { WorkspaceFileIndexService.isPath(targetPath, inside: $0) }) else {
            return
        }

        expandedRootIDs.insert(root.id)
        let relative = relativePath(for: targetPath, rootPath: root.path)
        guard !relative.isEmpty else { return }

        var current = ""
        for component in relative.split(separator: "/", omittingEmptySubsequences: true).map(String.init) {
            current = current.isEmpty ? component : "\(current)/\(component)"
            expandedDirectoryIDs.insert(directoryExpansionID(rootID: root.id, relativePath: current))
        }
    }

    private func relativePath(for path: String, rootPath: String) -> String {
        let standardizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let standardizedRoot = URL(fileURLWithPath: rootPath).standardizedFileURL.path
        if standardizedPath == standardizedRoot {
            return ""
        }
        guard standardizedPath.hasPrefix(standardizedRoot + "/") else {
            return URL(fileURLWithPath: path).lastPathComponent
        }
        return String(standardizedPath.dropFirst(standardizedRoot.count + 1))
    }

    private var overflowMenu: some View {
        Menu {
            Button {
                refreshFileIndex()
            } label: {
                Label("Refresh files", systemImage: "arrow.clockwise")
            }

            Button {
                if let fileURL = session.fileURL {
                    startDocumentLoad(fileURL, automatically: false)
                }
            } label: {
                Label("Reload current file", systemImage: "arrow.clockwise")
            }
            .disabled(!session.hasFile)

            Button {
                session.copyContentToPasteboard()
            } label: {
                Label(copyMenuTitle, systemImage: "doc.on.doc")
            }
            .disabled(!session.hasFile)

            Button {
                session.openExternal()
            } label: {
                Label("Open in Default App", systemImage: "arrow.up.forward.square")
            }
            .disabled(!session.hasFile)

            Button {
                session.revealInFinder()
            } label: {
                Label("Reveal in Finder", systemImage: "folder")
            }
            .disabled(!session.hasFile)

            Divider()

            Toggle(isOn: $showHiddenWorkspacePaths) {
                Label(
                    "Show hidden paths",
                    systemImage: showHiddenWorkspacePaths ? "eye" : "eye.slash"
                )
            }
            .help("Show dotfiles and tool folders such as .astra, .codex, and .claude. Internal task history stays hidden.")

            Toggle(isOn: $wrapLines) {
                Label("Wrap lines", systemImage: wrapLines ? "text.word.spacing" : "text.alignleft")
            }

            Toggle(isOn: $isPinnedToTask) {
                Label(
                    "Pin to task",
                    systemImage: isPinnedToTask ? "pin.fill" : "pin"
                )
            }

            Divider()

            Button {
                session.closeSelectedDocument()
            } label: {
                Label("Close current file", systemImage: "xmark")
            }
            .disabled(!session.hasFile)
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(ShelfToolbarButtonStyle())
        .fixedSize()
        .help("Files shelf options")
    }

    private var shouldShowSaveButton: Bool {
        session.canSaveSelectedDocument && (isEditing || session.isSelectedDocumentDirty)
    }

    private var copyMenuTitle: String {
        if session.selectedDocument?.kind.isTextBacked == true {
            "Copy Contents"
        } else {
            "Copy Path"
        }
    }

    @ViewBuilder
    private var documentBody: some View {
        if let document = session.selectedDocument {
            ShelfDocumentViewer(
                document: document,
                text: Binding(
                    get: { session.content },
                    set: { session.updateSelectedContent($0) }
                ),
                viewMode: $viewMode,
                isEditing: $isEditing,
                wrapLines: wrapLines,
                pausesLargePreview: shouldGateLargePreview(document),
                actions: ShelfDocumentViewer.Actions(
                    retry: { startDocumentLoad(document.fileURL, automatically: false) },
                    openExternal: { session.openExternal() },
                    revealInFinder: { session.revealInFinder() },
                    allowLargePreview: { allowLargePreview(document) }
                )
            )
        } else if session.isLoadingDocument {
            ProgressView("Preparing preview…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            noFileSelected
        }
    }

    private var noFileSelected: some View {
        VStack(spacing: 8) {
            Image(systemName: "folder")
                .font(Stanford.ui(28, weight: .regular))
                .foregroundStyle(.tertiary)

            Text("No file selected")
                .font(Stanford.body(16).weight(.semibold))
                .foregroundStyle(.secondary)

            Text("Choose a task or workspace file to preview it here.")
                .font(Stanford.caption(12))
                .foregroundStyle(.tertiary)

            Button {
                withAnimation(fileNavigatorAnimation) {
                    isFileNavigatorPresented = true
                }
            } label: {
                Label("Browse files", systemImage: "folder")
            }
            .buttonStyle(BrowseFilesToolbarButtonStyle(isActive: true))
            .padding(.top, 8)
            .accessibilityIdentifier("FilesShelfEmptyStateBrowseButton")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, 120)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func normalizeViewMode() {
        if session.selectedDocumentKind?.hasPreviewAndSource == true {
            if !isEditing {
                viewMode = .preview
            }
        } else {
            viewMode = .source
        }
    }

    private func shouldGateLargePreview(_ document: ShelfMarkdownDocument) -> Bool {
        document.pausesLargePreview(isAllowed: largePreviewDocumentIDs.contains(document.id))
    }

    private func allowLargePreviewForSelectedDocument() {
        guard let document = session.selectedDocument else { return }
        allowLargePreview(document)
    }

    private func allowLargePreview(_ document: ShelfMarkdownDocument) {
        largePreviewDocumentIDs.insert(document.id)
    }
}
