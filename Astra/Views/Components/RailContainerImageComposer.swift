import SwiftUI
import ASTRAModels

/// The Environment box's `Run in a container…`: one field for an image name.
/// ASTRA downloads the image when this Mac does not have it, checks it can run
/// a shell, and saves it as the workspace's environment. Nothing else to set.
struct RailContainerImageComposer: View {
    @ObservedObject var viewModel: WorkspaceDockerViewModel
    let workspace: Workspace
    /// Which work will run in the image. Beside an open task it stays above the
    /// field, also during a download, because that task may not be part of it.
    var scope: String?

    @State private var imageName = ""
    @FocusState private var isFieldFocused: Bool

    static let prompt = "Image, for example python:3.12"
    static let idleHint = "ASTRA downloads it if needed and runs this workspace's commands inside it."

    /// Beside a task the field is too narrow for the long prompt.
    static let shortPrompt = "python:3.12"
    static let downloadHint = "Name an image. ASTRA downloads it if this Mac does not have it."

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
            if let scope {
                Text(scope)
                    .font(Stanford.ui(12))
                    .foregroundStyle(Stanford.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                TextField(scope == nil ? Self.prompt : Self.shortPrompt, text: $imageName)
                    .font(Stanford.caption(12))
                    .textFieldStyle(.roundedBorder)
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
                        .controlSize(.small)
                        .disabled(trimmedName.isEmpty)
                        .help("Run this workspace's commands in this image")
                }

                Button(action: cancel) {
                    Image(systemName: "xmark")
                        .font(Stanford.ui(10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help(isPreparing ? "Stop getting the image ready" : "Cancel")
                .accessibilityLabel("Cancel choosing a container image")
            }

            Text(hint)
                .font(Stanford.caption(11))
                .foregroundStyle(failure == nil ? Color.secondary : Stanford.errorRed)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .onAppear {
            if let request { imageName = request.image }
            // Beside a task it can come back by itself, to say how a download
            // went, and then the person is typing somewhere else.
            isFieldFocused = scope == nil || request == nil
        }
    }

    private var hint: String {
        if let request, request.isPreparing { return Self.preparingHint(for: request.image) }
        return failure ?? (scope == nil ? Self.idleHint : Self.downloadHint)
    }

    private func submit() {
        viewModel.requestImage(named: trimmedName, for: workspace)
    }

    private func cancel() {
        viewModel.cancelImageRequest(for: workspace)
    }
}
