import Foundation

/// The file behind an open document, as it was when it was read or written. When
/// it is another one at the next look, something else wrote the file meanwhile.
struct ShelfDocumentFile: Equatable, Sendable {
    /// Without symbolic links, so two paths of one file have the same.
    let path: String
    let size: Int64
    let modifiedAt: Date?
    /// A program can give a file the date of another one (`cp -p`, `rsync -t`).
    /// It cannot choose these two: the number of the file on its disk, and when
    /// anything about it changed.
    private let number: UInt64
    private let changedAt: [Int]

    /// Nil when there is no file. It asks the disk.
    init?(at url: URL) {
        let path = Self.resolvedPath(of: url)
        var info = stat()
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path), lstat(path, &info) == 0 else { return nil }
        self.path = path
        size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        modifiedAt = attributes[.modificationDate] as? Date
        number = UInt64(info.st_ino)
        changedAt = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
    }

    /// Whether the file at `url` still has the text that was read, although it is
    /// not as it was: a program touched it, or wrote the same again. Only a file
    /// of the same size is read.
    func hasText(_ text: String, at url: URL) -> Bool {
        size == Int64(text.utf8.count) && (try? Data(contentsOf: url)) == Data(text.utf8)
    }

    /// The links alone are not enough: a disk that ignores upper case has more
    /// than one name for a file.
    static func resolvedPath(of url: URL) -> String {
        let resolved = URL(fileURLWithPath: url.path).resolvingSymlinksInPath()
        return (try? resolved.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath ?? resolved.path
    }
}
