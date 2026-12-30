import Foundation

/// The file behind an open document, as it was when it was read or written. When
/// it is another one at the next look, something else wrote the file meanwhile.
struct ShelfDocumentFile: Equatable, Sendable {
    /// Without symbolic links, so two paths of one file have the same.
    let path: String
    let size: Int64
    let modifiedAt: Date?

    /// Nil when there is no file. It asks the disk.
    init?(at url: URL) {
        let path = Self.resolvedPath(of: url)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        self.path = path
        size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        modifiedAt = attributes[.modificationDate] as? Date
    }

    /// The links alone are not enough: a disk that ignores upper case has more
    /// than one name for a file.
    static func resolvedPath(of url: URL) -> String {
        let resolved = URL(fileURLWithPath: url.path).resolvingSymlinksInPath()
        return (try? resolved.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath ?? resolved.path
    }
}
