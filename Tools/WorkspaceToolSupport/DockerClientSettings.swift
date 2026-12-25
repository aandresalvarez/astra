import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The settings of the Docker client ASTRA starts: none of the person's, and
/// no credential helper.
public enum DockerClientSettings {
    static let unavailableMessage = "ASTRA did not start Docker: it could not write the settings Docker would use for this run. Send the message again. If it happens again, restart ASTRA."

    static let contents = #"{"auths":{}}"# + "\n"

    /// Written each time, also over a file that is there: Docker starts the
    /// credential helper this file names. Links are not followed: a sandboxed
    /// run may write this folder, and ASTRA, which is not sandboxed, must not
    /// write through a link such a run left to a folder like `~/.docker`.
    public static func write(in directory: String) throws {
        // A relative path would name a folder in the checkout.
        guard directory.hasPrefix("/") else { throw POSIXError(.ENOENT) }
        // With a slash at its end, a link would be followed.
        let directory = URL(fileURLWithPath: directory, isDirectory: false).path
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let folder = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw failure() }
        defer { close(folder) }
        let draft = ".config-\(UUID().uuidString)"
        let file = openat(folder, draft, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw failure() }
        do {
            try FileHandle(fileDescriptor: file, closeOnDealloc: true).write(contentsOf: Data(contents.utf8))
            guard renameat(folder, draft, folder, "config.json") == 0 else { throw failure() }
        } catch {
            unlinkat(folder, draft, 0)
            throw error
        }
    }

    private static func failure() -> Error { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
