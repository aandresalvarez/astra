import SwiftUI
import SwiftData
import ASTRAModels

/// What "New tab" offers besides the files.
struct WorkspaceShelfStartOffers: Equatable {
    /// Files, Browser, Plan and Query, as far as they are there now. Not tabs:
    /// "Browser" makes one for each page.
    var items: [WorkspaceCanvasItem] = []
    var canUseBrowser: Bool { items.contains(.browser) }
}

extension WorkspaceCanvasItem {
    /// Its tile has the name and the sign of the tab that it opens.
    var tileTitle: String { WorkspaceShelfTab(canvasItem: self)?.title ?? "Browser" }
    var tileSymbolName: String { WorkspaceShelfTab(canvasItem: self)?.symbolName ?? WorkspaceShelfTab.pageSymbolName }
}

@MainActor
struct WorkspaceShelfStartActions {
    var open: (WorkspaceCanvasItem) -> Void
    var openFile: (URL) -> Void
    var openOutput: (String) -> Void
    var openAddress: (String) -> Void
}

/// "New tab": find a file, enter an address, or open one of the other tabs.
struct WorkspaceShelfStartPage: View {
    let workspace: Workspace?
    let task: AgentTask?
    let offers: WorkspaceShelfStartOffers
    /// Whether the person just asked for this page. It also comes back with a
    /// workspace, and must not take the caret from the composer then.
    let takesFocus: () -> Bool
    let actions: WorkspaceShelfStartActions

    @Environment(\.modelContext) private var modelContext
    @State private var text = ""
    @State private var finder = WorkspaceFileFinder()
    @State private var outputs = WorkspaceShelfOutputs()
    @FocusState private var isFieldFocused: Bool

    private var outputsKey: WorkspaceShelfOutputs.Key { .init(task: task, workspace: workspace) }
    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                field
                if query.isEmpty {
                    if !offers.items.isEmpty { cards }
                    if !outputs.rows.isEmpty { outputList }
                } else {
                    results
                }
            }
            .padding(24)
            .padding(.top, 20)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .task {
            guard takesFocus() else { return }
            // The field is not in the window yet when the page appears.
            try? await Task.sleep(for: .milliseconds(80))
            if !Task.isCancelled { isFieldFocused = true }
        }
        .task(id: outputsKey) { await outputs.load(outputsKey, container: modelContext.container) }
        .onChange(of: query) { _, query in
            guard let workspace, workspace.isLive, !query.isEmpty else { return finder.clear() }
            finder.search(query, in: workspace)
        }
    }

    // MARK: The field

    private var field: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Stanford.textSecondary)
                .accessibilityHidden(true)
            TextField(
                "", text: $text,
                prompt: Text("Find a file or enter a URL").foregroundStyle(Stanford.textTertiary)
            )
            .textFieldStyle(.plain)
            .focused($isFieldFocused)
            .onSubmit(submit)
            .accessibilityLabel("Find a file or enter a URL")
        }
        .font(Stanford.ui(15))
        .padding(.horizontal, 14)
        .frame(height: 42)
        .background(Stanford.cardBackground, in: RoundedRectangle(cornerRadius: Stanford.radiusLarge))
        .overlay {
            RoundedRectangle(cornerRadius: Stanford.radiusLarge)
                .strokeBorder(isFieldFocused ? Stanford.workspaceAccent : Stanford.workspaceBorder)
        }
    }

    private var address: WorkspaceShelfAddress { offers.canUseBrowser ? WorkspaceShelfAddress(query) : .none }

    private func submit() {
        guard !query.isEmpty else { return }
        switch WorkspaceShelfStartPick(
            query, firstFile: finder.bestHit(for: query)?.url, isSearching: finder.isSearching, canUseBrowser: offers.canUseBrowser
        ) {
        case .openAddress(let address): actions.openAddress(address)
        case .openFile(let url): actions.openFile(url)
        case .searchWeb(let words): searchWeb(words)
        case nil: break
        }
    }

    /// The search that the address field of an open page makes of such words.
    private func searchWeb(_ words: String) {
        if let url = ShelfBrowserAddress.searchURL(for: words) { actions.openAddress(url.absoluteString) }
    }

    @ViewBuilder
    private var results: some View {
        let address = address
        let hits = finder.hits
        if case .certain(let address) = address { addressRow(address) }
        if !hits.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                heading("Files")
                ForEach(hits) { hit in
                    WorkspaceShelfFileRow(symbolName: hit.symbolName, name: hit.name, folder: hit.folder, help: hit.url.path) {
                        actions.openFile(hit.url)
                    }
                }
                if finder.hasMore {
                    Text("There are more. Type more of the name.")
                        .font(Stanford.ui(12))
                        .foregroundStyle(Stanford.textSecondary)
                        .padding(.top, 4)
                }
            }
        } else if !finder.isSearching {
            switch address {
            case .certain: EmptyView()
            case .possible(let address): addressRow(address)
            case .none:
                Text(WorkspaceFileSearch.nothingFound(partialCount: finder.partialCount))
                    .font(Stanford.ui(14))
                    .foregroundStyle(Stanford.textSecondary)
            }
        }
        // Not before the files: they would push it away under the pointer.
        if offers.canUseBrowser, !hits.isEmpty || !finder.isSearching,
           let words = WorkspaceShelfAddress.webSearch(for: query) {
            let title = "Search the web for “\(words)”"
            WorkspaceShelfFileRow(symbolName: "magnifyingglass", name: title, folder: "", help: title) {
                searchWeb(words)
            }
        }
    }

    private func addressRow(_ address: String) -> some View {
        WorkspaceShelfFileRow(symbolName: "globe", name: "Open \(query)", folder: "", help: address) {
            actions.openAddress(address)
        }
    }

    // MARK: Without text

    private var cards: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("Open")
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 104, maximum: 180), spacing: 10)], alignment: .leading, spacing: 10
            ) {
                ForEach(offers.items, id: \.self) { item in
                    Button { actions.open(item) } label: { card(item) }.buttonStyle(.plain)
                }
            }
        }
    }

    private func card(_ item: WorkspaceCanvasItem) -> some View {
        let shape = RoundedRectangle(cornerRadius: Stanford.radiusLarge)
        return VStack(alignment: .leading, spacing: 10) {
            Image(systemName: item.tileSymbolName)
                .font(Stanford.ui(16))
                .foregroundStyle(Stanford.workspaceAccent)
                .frame(height: 18)
                .accessibilityHidden(true)
            Text(item.tileTitle)
                .font(Stanford.ui(14, weight: .medium))
                .foregroundStyle(Stanford.black)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Stanford.cardBackground, in: shape)
        .overlay { shape.strokeBorder(Stanford.workspaceBorder) }
        .contentShape(shape)
    }

    private var outputList: some View {
        VStack(alignment: .leading, spacing: 4) {
            heading(task.flatMap { $0.isLive ? "Outputs of \($0.title)" : nil } ?? "Latest outputs")
            ForEach(outputs.rows) { row in
                WorkspaceShelfFileRow(symbolName: row.symbolName, name: row.name, folder: row.folder, help: row.path) {
                    actions.openOutput(row.path)
                }
            }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text)
            .font(Stanford.ui(13, weight: .semibold))
            .foregroundStyle(Stanford.textSecondary)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct WorkspaceShelfFileRow: View {
    let symbolName: String
    let name: String
    let folder: String
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbolName)
                    .foregroundStyle(Stanford.textSecondary)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(name)
                    .foregroundStyle(Stanford.black)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                Spacer(minLength: 12)
                Text(folder)
                    .font(Stanford.ui(12))
                    .foregroundStyle(Stanford.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(Stanford.ui(14))
            .padding(.horizontal, 8)
            .frame(height: 34)
            .background(
                isHovered ? Color.primary.opacity(Stanford.fillSoft) : .clear,
                in: RoundedRectangle(cornerRadius: Stanford.radiusSmall)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -8)
        .onHover { isHovered = $0 }
        .help(help)
    }
}
