import CoreGraphics
import Foundation
import SwiftUI

enum ShelfTextViewMode: String, Hashable {
    case preview
    case source
}

extension ShelfTextDocumentKind {
    /// Whether the kind can be read rendered as well as raw.
    var hasPreviewAndSource: Bool { self == .markdown || self == .json }
}

extension ShelfMarkdownDocument {
    /// A large text is described first and shown when the person asks for it.
    /// Unsaved text is always shown.
    func pausesLargePreview(isAllowed: Bool) -> Bool {
        isLargePreview && !isDirty && !isAllowed
    }
}

/// What the viewer says about a document, in words.
enum ShelfDocumentFacts {
    private static let sizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter
    }()

    static func sizeLabel(_ size: Int64) -> String {
        guard size > 0 else { return "" }
        return sizeFormatter.string(fromByteCount: size)
    }

    static func imageSizeLabel(_ size: CGSize) -> String {
        "\(Int(size.width)) x \(Int(size.height))"
    }

    static func lineCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return text.split(separator: "\n", omittingEmptySubsequences: false).count
    }
}

/// Rendered or raw. Only for a kind that has both.
struct ShelfDocumentModePicker: View {
    let kind: ShelfTextDocumentKind
    @Binding var viewMode: ShelfTextViewMode

    var body: some View {
        if kind == .markdown {
            Picker("", selection: $viewMode) {
                Label("Preview", systemImage: "doc.richtext")
                    .tag(ShelfTextViewMode.preview)
                Label("Source", systemImage: "curlybraces")
                    .tag(ShelfTextViewMode.source)
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 142)
            .help("Switch between rendered Markdown and source")
        } else if kind == .json {
            Picker("", selection: $viewMode) {
                Label("Pretty", systemImage: "curlybraces")
                    .tag(ShelfTextViewMode.preview)
                Label("Source", systemImage: "doc.plaintext")
                    .tag(ShelfTextViewMode.source)
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 136)
            .help("Switch between formatted JSON and source")
        }
    }
}

/// The line under a document in the Files shelf.
struct ShelfDocumentStatusBar: View {
    let document: ShelfMarkdownDocument
    let isEditing: Bool
    let pausesLargePreview: Bool

    var body: some View {
        let size = ShelfDocumentFacts.sizeLabel(document.fileByteSize)
        HStack(spacing: 12) {
            Label(document.kind.displayName, systemImage: document.kind.systemImage)
            if !size.isEmpty {
                Text(size)
            }
            if let imageSize = document.imageSize {
                Text(ShelfDocumentFacts.imageSizeLabel(imageSize))
            }
            if document.kind.isTextBacked, document.errorMessage == nil {
                let lineCount = ShelfDocumentFacts.lineCount(document.content)
                Text("\(lineCount) \(lineCount == 1 ? "line" : "lines")")
                Text("\(document.content.count) characters")
            }
            if pausesLargePreview {
                Label("Large preview paused", systemImage: "pause.circle")
                    .foregroundStyle(Stanford.poppy)
            }
            if document.isDirty {
                Label("Unsaved changes", systemImage: "circle.fill")
                    .foregroundStyle(Stanford.cardinalRed)
            }
            if let saveErrorMessage = document.saveErrorMessage {
                Label(saveErrorMessage, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Stanford.poppy)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            Label(isEditing ? "Editing" : "Read-only", systemImage: isEditing ? "pencil" : "lock")
        }
        .font(Stanford.caption(11))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }
}
