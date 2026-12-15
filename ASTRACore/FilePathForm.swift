import Foundation

/// Lexical facts about a path string, answered without Foundation's URL
/// round trip or the filesystem.
public enum FilePathForm {
    /// Whether `path` is absolute and already reads the way
    /// `URL(fileURLWithPath: path).standardizedFileURL.path` would write it,
    /// so a caller handling tens of thousands of paths can skip that round
    /// trip. Conservative: a path with any component standardizing could
    /// change (`.`, `..`, an empty one, a trailing slash, a tilde, or the
    /// `/private` prefix it may strip after asking the filesystem) answers
    /// false and is left to Foundation.
    ///
    /// One pass over the UTF-8 bytes: `String.contains` with a substring goes
    /// through Foundation, and was slower than the round trip it replaces.
    public static func isStandardizedAbsolute(_ path: String) -> Bool {
        let slash = UInt8(ascii: "/"), dot = UInt8(ascii: "."), tilde = UInt8(ascii: "~")
        let bytes = path.utf8
        guard bytes.count > 1, bytes.first == slash, bytes.last != slash,
              path != "/private", !path.hasPrefix("/private/") else { return false }
        var componentLength = 0
        var componentIsDots = true
        for byte in bytes.dropFirst() {
            if byte == tilde { return false }
            if byte == slash {
                // An empty component, or one that is "." or "..".
                if componentLength == 0 || (componentIsDots && componentLength <= 2) { return false }
                componentLength = 0
                componentIsDots = true
            } else {
                componentLength += 1
                if byte != dot { componentIsDots = false }
            }
        }
        return !(componentIsDots && componentLength <= 2)
    }

    /// `path` and each folder above it, nearest first and ending at `/`;
    /// empty for a path that is not absolute.
    ///
    /// The list comes from the path's own components, so it is finite
    /// whatever Foundation answers for the parent of `/`. That answer
    /// depends on the macOS version: `URL.deletingLastPathComponent()` gives
    /// `/` on current macOS and `/..` on macOS 15, where a walk that stops
    /// once a folder's parent is the folder itself never ends. Use this
    /// instead of such a walk.
    ///
    /// Lexical: empty components and a trailing slash are dropped, `.` and
    /// `..` are kept as written, so pass a standardized path.
    public static func ancestors(of path: String) -> [String] {
        guard path.utf8.first == UInt8(ascii: "/") else { return [] }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        var ancestors: [String] = []
        ancestors.reserveCapacity(components.count + 1)
        for count in stride(from: components.count, to: 0, by: -1) {
            ancestors.append("/" + components.prefix(count).joined(separator: "/"))
        }
        ancestors.append("/")
        return ancestors
    }
}
