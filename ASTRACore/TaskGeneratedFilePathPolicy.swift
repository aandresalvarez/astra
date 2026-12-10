import Foundation

/// Pure file-extension checks extracted from `Astra/Services/Tasks/TaskGeneratedFiles.swift`
/// as part of Track A2.1 (finishing A2's Models cycle-break), so
/// `Astra/Models/Artifact.swift` can depend on them without pulling in the
/// rest of that file's Shelf-infrastructure-coupled logic
/// (`CoreShelfRegistry`, `HostFileAccessBroker`, `ShelfArtifactRouter`).
public enum TaskGeneratedFilePathPolicy {
    private static let markdownExtensions: Set<String> = ["md", "markdown", "qmd"]

    public static func isHTMLFile(_ path: String) -> Bool {
        ["html", "htm"].contains(pathExtension(path))
    }

    public static func isMarkdownFile(_ path: String) -> Bool {
        markdownExtensions.contains(pathExtension(path))
    }

    public static func isSQLFile(_ path: String) -> Bool {
        pathExtension(path) == "sql"
    }

    /// The extension, lowercased. `URL(fileURLWithPath:)` without
    /// `isDirectory` stats the path to learn whether it is a folder, and these
    /// checks run once per file of a task's listing, on the main actor too.
    /// The extension does not depend on the answer.
    private static func pathExtension(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: false).pathExtension.lowercased()
    }
}
