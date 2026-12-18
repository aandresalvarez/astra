import SwiftUI

/// The Environment box's `Run in a container…`: one field for an image name.
/// ASTRA downloads the image when this Mac does not have it, checks it can run
/// a shell, and saves it as the workspace's environment. Nothing else to set.
struct RailContainerImageComposer: View {
    let viewModel: WorkspaceDockerViewModel
    let onClose: () -> Void

    @State private var imageName = ""
    @State private var failure: String?
    @State private var preparation: Task<Void, Never>?
    @FocusState private var isFieldFocused: Bool

    static let prompt = "Image, for example python:3.12"
    static let idleHint = "ASTRA downloads it if needed and runs this workspace's commands inside it."

    static func preparingHint(for image: String) -> String {
        "Getting \(image) ready. A first download can take a few minutes."
    }

    private var isPreparing: Bool { preparation != nil }

    private var trimmedName: String {
        imageName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField(Self.prompt, text: $imageName)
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
        .onAppear { isFieldFocused = true }
    }

    private var hint: String {
        if isPreparing { return Self.preparingHint(for: trimmedName) }
        return failure ?? Self.idleHint
    }

    private func submit() {
        let image = trimmedName
        guard !image.isEmpty, !isPreparing else { return }
        failure = nil
        preparation = Task {
            let message = await viewModel.useImage(named: image)
            guard !Task.isCancelled else { return }
            preparation = nil
            if let message {
                failure = message
            } else {
                onClose()
            }
        }
    }

    /// Only the person stops a download; hiding the rail does not.
    private func cancel() {
        preparation?.cancel()
        onClose()
    }
}
