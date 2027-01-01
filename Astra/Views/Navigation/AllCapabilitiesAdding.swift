import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import ASTRACore
import ASTRAModels

/// The panels of "Add", and today's editor. They are the ones of today's window;
/// only the way in is new. Each of them works for a workspace.
struct AllCapabilitiesAdding: ViewModifier {
    @Bindable var state: CapabilityPagesState
    /// The one the person was in.
    let workspace: Workspace?
    let findWorkspace: (UUID) -> Workspace?
    /// What this Mac has, to tell an update from a new one.
    let installed: () -> [PluginPackage]

    @Environment(\.modelContext) private var modelContext
    @State private var isChoosingFile = false
    @State private var fileReview: CapabilityImportReview?
    @State private var stagedReview: PluginStagedReview?
    @State private var serverText = ""
    @State private var serverRequest: MCPInstallChatRequest?
    /// Shown once the first panel is gone: a window has one sheet at a time.
    @State private var nextServerRequest: MCPInstallChatRequest?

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
            .sheet(item: panel, onDismiss: showNextServer) { addition in
                if let workspace, workspace.isLive { sheet(addition, in: workspace) }
            }
            .fileImporter(isPresented: $isChoosingFile, allowedContentTypes: [.json]) { result in
                guard case .success(let url) = result else { return }
                // It reads files and looks for programs, so not on the main actor.
                Task {
                    let report = await Task.detached(priority: .userInitiated) {
                        CapabilityPackageValidator.validateSource(
                            at: url, installedPackages: CapabilityLibrary().installedPackages(), checkPrerequisites: true
                        )
                    }.value
                    fileReview = CapabilityImportReview(report: report)
                }
            }
            .sheet(item: $state.editor, onDismiss: editorClosed) { request in
                if let workspace = findWorkspace(request.workspace), workspace.isLive {
                    CapabilityEditorSheet(request: request, workspace: workspace)
                }
            }
            .sheet(item: $fileReview) { review in
                CapabilityImportReviewSheet(review: review, onCancel: { fileReview = nil }, onImport: importFile)
            }
            .sheet(item: $serverRequest) { request in
                if let workspace, workspace.isLive {
                    CapabilityMCPInstallReviewSheet(
                        request: request, workspace: workspace, onCancel: { serverRequest = nil },
                        onInstalled: { package in
                            serverRequest = nil
                            state.showNewCapability(package.id)
                        }
                    )
                }
            }
            .alert(
                stagedReview.map { "\($0.package.name) \($0.package.version) is waiting for review" } ?? "",
                isPresented: Binding(get: { stagedReview != nil }, set: { if !$0 { stagedReview = nil } }),
                presenting: stagedReview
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

    private var panel: Binding<AllCapabilitiesAddition?> {
        Binding(
            get: { state.addition == .file ? nil : state.addition },
            set: { if $0 == nil { state.addition = nil } }
        )
    }

    @ViewBuilder
    private func sheet(_ addition: AllCapabilitiesAddition, in workspace: Workspace) -> some View {
        switch addition {
        case .create:
            CapabilityCreationWizardView(workspace: workspace) { package, enableHere, sourceURL in
                create(package, enableHere: enableHere, sourceURL: sourceURL, in: workspace)
            }
        case .server:
            MCPInstallTargetPasteSheet(
                targetText: $serverText, onCancel: { state.addition = nil }, onReview: reviewServer
            )
        case .source:
            AllCapabilitiesSources(workspace: workspace, installed: installed(), onImported: imported) {
                state.addition = nil
            }
        case .file:
            EmptyView()
        }
    }

    private func create(_ package: PluginPackage, enableHere: Bool, sourceURL: URL?, in workspace: Workspace) {
        Task {
            // The approvals are a file, so they are read off the main actor.
            let records = await Task.detached(priority: .userInitiated) { CapabilityApprovalStore().records() }.value
            guard workspace.isLive else { return }
            let failed = work.onPage {
                _ = try service.create(
                    package, enableHere: enableHere, sourceURL: sourceURL, workspace: workspace,
                    modelContext: modelContext,
                    policyContext: PluginCatalogApprovalState.policyContext(
                        workspace: workspace, approvalRecords: records
                    ),
                    traceID: AuditTrace.make(enableHere ? "capability-create-enable" : "capability-create")
                )
            }
            if !failed { state.showNewCapability(package.id) }
        }
    }

    private func importFile(_ report: CapabilityPackageValidationReport) {
        fileReview = nil
        guard let workspace, workspace.isLive else { return }
        work.onPage {
            let result = try service.importPlugin(
                report, workspace: workspace, modelContext: modelContext, traceID: AuditTrace.make("capability-import")
            )
            imported(result)
        }
    }

    private func imported(_ result: CapabilityPackageImportResult) {
        if result.staged {
            state.addition = nil
            work.onPage { stagedReview = try service.reviewStaged(id: result.package.id) }
        } else if state.addition == nil {
            state.showNewCapability(result.package.id)
        }
    }

    private func reviewServer() {
        switch MCPInstallChatCommand.installResult(input: "/mcp \(serverText)") {
        case .request(let request):
            nextServerRequest = request
            serverText = ""
        case .failure(let failure):
            state.failure = CapabilityFailure(message: failure.message)
        case nil:
            state.failure = CapabilityFailure(message: "Paste an npm, uvx, Docker, JSON or HTTPS target of an MCP server.")
        }
        state.addition = nil
    }

    /// The page starts again, so that it reads everything that the editor may
    /// have changed.
    private func editorClosed() {
        service.editorClosed(modelContext: modelContext)
        state.startPage()
    }

    private func showNextServer() {
        serverRequest = nextServerRequest
        nextServerRequest = nil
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
