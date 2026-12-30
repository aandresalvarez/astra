import AppKit
import SwiftUI

/// The content of one open document: rendered, as source, as an image, or as a
/// short description when it cannot be shown here. The Files shelf and the
/// workspace pages both use it, so a file looks the same in each.
///
/// Whoever shows it owns the mode, the editing state and the document.
struct ShelfDocumentViewer: View {
    struct Actions {
        let retry: () -> Void
        let openExternal: () -> Void
        let revealInFinder: () -> Void
        let allowLargePreview: () -> Void
    }

    let document: ShelfMarkdownDocument
    /// The live text of the document, for the editor.
    @Binding var text: String
    @Binding var viewMode: ShelfTextViewMode
    @Binding var isEditing: Bool
    let wrapLines: Bool
    let pausesLargePreview: Bool
    let actions: Actions

    private var effectiveViewMode: ShelfTextViewMode {
        document.kind.hasPreviewAndSource ? viewMode : .source
    }

    var body: some View {
        if let errorMessage = document.errorMessage {
            fileUnavailableView(errorMessage)
        } else if pausesLargePreview {
            largeFileOverview
        } else if document.kind == .image {
            imagePreviewBody
        } else if document.kind == .unsupported {
            unsupportedFileOverview()
        } else if effectiveViewMode == .preview, document.kind == .markdown {
            if document.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView {
                    Label("Empty Markdown file", systemImage: "doc.richtext")
                } description: {
                    Text("Switch to Source to edit this file.")
                } actions: {
                    Button("Edit Source") {
                        viewMode = .source
                        isEditing = true
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SelectableMarkdownDocumentView(
                    text: document.content,
                    signature: document.contentSignature
                )
                .background(ShelfChrome.contentSurface)
            }
        } else if effectiveViewMode == .preview, document.kind == .json {
            jsonPreviewBody
        } else if isEditing {
            ShelfTextEditorView(
                text: $text,
                isEditable: true,
                wrapLines: wrapLines
            )
            .background(ShelfChrome.contentSurface)
        } else {
            ShelfSyntaxHighlightedTextView(
                text: document.content,
                language: ShelfSyntaxLanguage.infer(from: document.fileURL, kind: document.kind),
                wrapLines: wrapLines,
                signature: document.contentSignature
            )
            .background(ShelfChrome.contentSurface)
        }
    }

    private func fileUnavailableView(_ message: String) -> some View {
        ContentUnavailableView {
            Label("File unavailable", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            HStack(spacing: 10) {
                Button(action: actions.retry) {
                    Label("Retry", systemImage: "arrow.clockwise")
                }

                Button(action: actions.openExternal) {
                    Label("Open External", systemImage: "arrow.up.forward.square")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var imagePreviewBody: some View {
        if let preview = document.imagePreview {
            GeometryReader { proxy in
                ZStack {
                    ShelfChrome.contentSurface

                    ScrollView([.horizontal, .vertical]) {
                        Image(nsImage: preview.image)
                            .resizable()
                            .interpolation(.medium)
                            .scaledToFit()
                            .frame(
                                maxWidth: max(proxy.size.width - 48, 120),
                                maxHeight: max(proxy.size.height - 48, 120)
                            )
                            .padding(24)
                    }
                }
            }
        } else {
            unsupportedFileOverview(
                title: "Image preview unavailable",
                message: "Open this file in its default app to inspect it."
            )
        }
    }

    @ViewBuilder
    private var jsonPreviewBody: some View {
        if let errorMessage = document.jsonErrorMessage {
            ContentUnavailableView {
                Label("Invalid JSON", systemImage: "exclamationmark.triangle")
            } description: {
                Text(errorMessage)
            } actions: {
                Button("Open Source") {
                    viewMode = .source
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ShelfChrome.contentSurface)
        } else {
            ShelfSyntaxHighlightedTextView(
                text: document.formattedJSONContent ?? document.content,
                language: .json,
                wrapLines: wrapLines,
                signature: "\(document.contentSignature)|pretty-json"
            )
            .background(ShelfChrome.contentSurface)
        }
    }

    // MARK: Descriptions

    private func unsupportedFileOverview(
        title: String = "No inline preview",
        message: String = "This file type can be opened in its default app."
    ) -> some View {
        VStack(spacing: 16) {
            Image(systemName: document.kind.systemImage)
                .font(.system(size: 36, weight: .regular))
                .foregroundStyle(.tertiary)

            VStack(spacing: 5) {
                Text(title)
                    .font(Stanford.ui(20, weight: .semibold))
                    .foregroundStyle(.primary)

                documentTitle

                Text(message)
                    .font(Stanford.caption(11))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                fileFactRow("Type", value: document.kind.displayName, systemImage: document.kind.systemImage)
                fileFactRow("Size", value: ShelfDocumentFacts.sizeLabel(document.fileByteSize), systemImage: "externaldrive")
                if let imageSize = document.imageSize {
                    fileFactRow("Dimensions", value: ShelfDocumentFacts.imageSizeLabel(imageSize), systemImage: "aspectratio")
                }
                if let modifiedAt = document.modifiedAt {
                    fileFactRow("Modified", value: modifiedAt.formatted(date: .abbreviated, time: .shortened), systemImage: "clock")
                }
                fileFactRow("Path", value: document.fileURL.path, systemImage: "point.topleft.down.curvedto.point.bottomright.up")
            }
            .frame(width: 360, alignment: .leading)

            HStack(spacing: 10) {
                Button(action: actions.openExternal) {
                    Label("Open External", systemImage: "arrow.up.forward.square")
                }

                Button(action: actions.revealInFinder) {
                    Label("Reveal", systemImage: "folder")
                }

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(document.fileURL.path, forType: .string)
                } label: {
                    Label("Copy Path", systemImage: "doc.on.doc")
                }
            }
            .controlSize(.small)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ShelfChrome.contentSurface)
    }

    private var largeFileOverview: some View {
        VStack(spacing: 16) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 34, weight: .regular))
                .foregroundStyle(.tertiary)

            VStack(spacing: 5) {
                Text("Large file")
                    .font(Stanford.ui(20, weight: .semibold))
                    .foregroundStyle(.primary)

                documentTitle
            }

            VStack(alignment: .leading, spacing: 8) {
                fileFactRow("Type", value: document.kind.displayName, systemImage: document.kind.systemImage)
                fileFactRow("Size", value: ShelfDocumentFacts.sizeLabel(document.fileByteSize), systemImage: "externaldrive")
                fileFactRow("Lines", value: "\(ShelfDocumentFacts.lineCount(document.content))", systemImage: "text.alignleft")
                if let modifiedAt = document.modifiedAt {
                    fileFactRow("Modified", value: modifiedAt.formatted(date: .abbreviated, time: .shortened), systemImage: "clock")
                }
            }
            .frame(width: 320, alignment: .leading)

            HStack(spacing: 10) {
                Button {
                    actions.allowLargePreview()
                    if document.kind == .json {
                        viewMode = .preview
                    }
                } label: {
                    Label(document.kind == .json ? "Open Pretty Preview" : "Preview Anyway", systemImage: "doc.text")
                }

                Button {
                    actions.allowLargePreview()
                    viewMode = .source
                    isEditing = false
                } label: {
                    Label("Open Source", systemImage: "doc.plaintext")
                }

                Button(action: actions.openExternal) {
                    Label("Open External", systemImage: "arrow.up.forward.square")
                }
            }
            .controlSize(.small)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ShelfChrome.contentSurface)
    }

    private var documentTitle: some View {
        Text(document.title)
            .font(Stanford.caption(12).weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(document.fileURL.path)
    }

    private func fileFactRow(_ title: String, value: String, systemImage: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(Stanford.ui(11, weight: .medium))
                .foregroundStyle(Stanford.lagunita)
                .frame(width: 15)

            Text(title)
                .font(Stanford.caption(11).weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 76, alignment: .leading)

            Text(value.isEmpty ? "0 bytes" : value)
                .font(Stanford.caption(11))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
