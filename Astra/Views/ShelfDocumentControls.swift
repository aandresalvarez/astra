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
            FormChoice("View", selection: $viewMode, values: [.preview, .source]) {
                $0 == .preview ? "Preview" : "Source"
            }
            .controlSize(.small)
            .frame(width: 142)
            .help("Switch between rendered Markdown and source")
        } else if kind == .json {
            FormChoice("View", selection: $viewMode, values: [.preview, .source]) {
                $0 == .preview ? "Pretty" : "Source"
            }
            .controlSize(.small)
            .frame(width: 136)
            .help("Switch between formatted JSON and source")
        }
    }
}
