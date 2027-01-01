import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import ASTRACore
import ASTRAModels

/// The panels that "Add" still opens, and today's editor. They are the ones of
/// today's window; only the way in is new. Each of them works for a workspace.
struct AllCapabilitiesAdding: ViewModifier {
    @Bindable var state: CapabilityPagesState
    /// The one the person was in.
    let workspace: Workspace?
    let findWorkspace: (UUID) -> Workspace?
    /// What this Mac has, to tell an update from a new one.
    let installed: () -> [PluginPackage]

    @Environment(\.modelContext) private var modelContext
    @State private var isChoosingFile = false

    private var service: CapabilityCatalogActionService { CapabilityCatalogActionService() }
    private var work: CapabilityPageWork { CapabilityPageWork(state: state) }

    func body(content: Content) -> some View {
        content
            .onChange(of: state.addition) {
                // The panel of the system is no sheet of ours.
                guard state.addition == .file else { return }
                state.addition = nil
                isChoosingFile = true
            }
            .sheet(isPresented: isSourceOpen) {
                if let workspace, workspace.isLive {
                    AllCapabilitiesSources(workspace: workspace, installed: installed(), onImported: imported) {
                        state.addition = nil
                    }
                }
            }
            .fileImporter(isPresented: $isChoosingFile, allowedContentTypes: [.json]) { result in
                guard case .success(let url) = result else { return }
                Task { state.review(await CapabilityFilePreview.read(url)) }
            }
            .sheet(item: $state.editor, onDismiss: editorClosed) { request in
                if let workspace = findWorkspace(request.workspace), workspace.isLive {
                    CapabilityEditorSheet(request: request, workspace: workspace)
                }
            }
            .alert(
                state.stagedReview.map { review in
                    let name = CapabilityFileText.line(review.package.name, limit: CapabilityFileText.nameLimit)
                    return "\(name) \(review.package.version) is waiting for review"
                } ?? "",
                isPresented: Binding(get: { state.stagedReview != nil }, set: { if !$0 { state.stagedReview = nil } }),
                presenting: state.stagedReview
            ) { draft in
                Button("Approve and update") {
                    work.onPage { try service.approveStaged(draft, modelContext: modelContext) }
                }
                Button("Discard", role: .destructive) {
                    work.onPage { try service.discardStaged(draft, modelContext: modelContext) }
                }
                Button("Later", role: .cancel) {}
            } message: { _ in
                Text("The approved version stays in use in every workspace until you approve this one.")
            }
    }

    private var isSourceOpen: Binding<Bool> {
        Binding(get: { state.addition == .source }, set: { if !$0 { state.addition = nil } })
    }

    private func imported(_ result: CapabilityPackageImportResult) {
        if result.staged {
            state.addition = nil
            work.review(result.package.id, by: service)
        } else if state.addition == nil {
            state.showNewCapability(result.package.id)
        }
    }

    /// The page starts again, so that it reads everything that the editor may
    /// have changed.
    private func editorClosed() {
        service.editorClosed(modelContext: modelContext)
        state.startPage()
    }
}

/// Today's window, open at one capability or one connection.
private struct CapabilityEditorSheet: View {
    let workspace: Workspace
    @State private var tab: ConfigureTab
    @State private var item: UUID?
    @State private var package: String?

    init(request: CapabilityEditorRequest, workspace: Workspace) {
        self.workspace = workspace
        switch request.subject {
        case .capability(let id):
            _tab = State(initialValue: .capabilities)
            _package = State(initialValue: id)
        case .connection(let id):
            _tab = State(initialValue: .connectors)
            _item = State(initialValue: id)
        }
    }

    var body: some View {
        ConfigureView(
            workspace: workspace, selectedTab: $tab, selectedFocusItemID: $item,
            selectedFocusCapabilityPackageID: $package
        )
    }
}

/// The places that capabilities come from, and what each one offers.
private struct AllCapabilitiesSources: View {
    let workspace: Workspace
    let installed: [PluginPackage]
    let onImported: (CapabilityPackageImportResult) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Add from a source")
                    .font(Stanford.heading(18))
                    .foregroundStyle(Stanford.black)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                CapabilityQuietButton("Done", style: .bordered, action: onClose).keyboardShortcut(.cancelAction)
            }
            ScrollView {
                PluginSourcesSection(workspace: workspace, installed: installed, onImported: onImported)
            }
        }
        .padding(20)
        .frame(width: 600, height: 480)
    }
}
