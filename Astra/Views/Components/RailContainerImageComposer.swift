import SwiftUI
import ASTRAModels

/// "Run in a container…" beside a task: one field for an image name.
/// ASTRA downloads the image when this Mac does not have it, checks it can run
/// a shell, and saves it as the workspace's environment. Nothing else to set.
struct RailContainerImageComposer: View {
    @ObservedObject var viewModel: WorkspaceDockerViewModel
    let workspace: Workspace
    /// Which work will run in the image. It stays above the field, also during
    /// a download, because the open task may not be part of it.
    let scope: String

    @State private var imageName = ""
    @FocusState private var isFieldFocused: Bool

    /// The field is too narrow for more words.
    static let prompt = "python:3.12"
    static let idleHint = "Name an image. ASTRA downloads it if this Mac does not have it."

    static func preparingHint(for image: String) -> String {
        "Getting \(image) ready. A first download can take a few minutes."
    }

    private var request: WorkspaceDockerViewModel.ImageRequest? { viewModel.imageRequests[workspace.id] }
    private var isPreparing: Bool { request?.isPreparing == true }
    private var failure: String? { if case .failed(_, let reason) = request { reason } else { nil } }

    private var trimmedName: String {
        imageName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(scope)
                .font(Stanford.ui(12))
                .foregroundStyle(Stanford.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                TextField(Self.prompt, text: $imageName)
                    .formField()
                    .controlSize(.small)
                    .disabled(isPreparing)
                    .focused($isFieldFocused)
                    .onSubmit(submit)
                    .accessibilityLabel("Container image")

                if isPreparing {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Getting the image ready")
                } else {
                    Button("Use", action: submit)
                        .formButton()
                        .controlSize(.small)
                        .disabled(trimmedName.isEmpty)
                        .help("Run this workspace's commands in this image")
                }

                Button(action: cancel) {
                    Image(systemName: "xmark")
                        .font(Stanford.ui(10, weight: .semibold))
                        .foregroundStyle(Stanford.textTertiary)
                }
                .buttonStyle(.plain)
                .help(isPreparing ? "Stop getting the image ready" : "Cancel")
                .accessibilityLabel("Cancel choosing a container image")
            }

            Text(hint)
                .font(Stanford.caption(11))
                .foregroundStyle(failure == nil ? Stanford.textSecondary : Stanford.errorRed)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .onAppear {
            if let request { imageName = request.image }
            // It can come back by itself, to say how a download went, and then
            // the person is typing somewhere else.
            isFieldFocused = request == nil
        }
    }

    private var hint: String {
        if let request, request.isPreparing { return Self.preparingHint(for: request.image) }
        return failure ?? Self.idleHint
    }

    private func submit() {
        viewModel.requestImage(named: trimmedName, for: workspace)
    }

    private func cancel() {
        viewModel.cancelImageRequest(for: workspace)
    }
}
