import Foundation

/// A throwaway copy of one project from `Tests/Fixtures/ContainerProjects`.
/// Read from the source tree: the files are dot folders and Dockerfiles, which
/// a resource bundle would have to be told about one by one.
struct ContainerProjectFixture {
    let root: URL
    var path: String { root.path }

    private static var source: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ContainerProjects", isDirectory: true)
    }

    private static func emptyFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-container-project-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    init(_ name: String) throws {
        let parent = try Self.emptyFolder()
        root = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.copyItem(at: Self.source.appendingPathComponent(name, isDirectory: true), to: root)
    }

    /// A project written by the test, as relative path and contents.
    init(files: [String: String]) throws {
        root = try Self.emptyFolder().appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (path, contents) in files { try write(contents, to: path) }
    }

    func url(_ relative: String) -> URL { root.appendingPathComponent(relative) }

    func write(_ contents: String, to relative: String) throws {
        let file = url(relative)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try contents.write(to: file, atomically: true, encoding: .utf8)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }
}
