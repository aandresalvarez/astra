import Foundation
import ASTRACore

/// The IDs of a capability that a person makes, and of its parts. A name can be
/// in any script; an ID has only what a file name and a permission may have.
enum CapabilityFormID {
    private static let limit = 60

    /// "Revisión de datos" → "revision-de-datos".
    static func slug(_ text: String) -> String {
        let latin = text.applyingTransform(StringTransform("Any-Latin; Latin-ASCII"), reverse: false) ?? text
        let mapped = latin.lowercased().unicodeScalars.map { isPlain($0) ? Character($0) : "-" }
        let words = String(mapped).split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        let short = String(words.prefix(limit)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return short.isEmpty ? "capability" : short
    }

    /// The ID a package of this name gets: `base`, or `base-2` and so on when
    /// another one has it. Two IDs that end up in one file count as the same.
    static func free(_ base: String, installed: [PluginPackage]) -> String {
        let ids = Set(installed.map { $0.id.lowercased() })
        let files = Set(installed.map { CapabilityLibrary.safeFileName(for: $0.id).lowercased() })
        return numbered(base) { id in
            ids.contains(id.lowercased()) || files.contains(CapabilityLibrary.safeFileName(for: id).lowercased())
        }
    }

    /// The ID of an MCP server. Tasks know a server only by it, so no two
    /// capabilities may have the same one.
    static func freeServer(_ base: String, installed: [PluginPackage]) -> String {
        let taken = Set(installed.flatMap(\.mcpServers).map {
            $0.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        return numbered(base) { taken.contains($0.lowercased()) }
    }

    /// Whether an update of the package with this ID can be installed. The old
    /// editor could make one with letters that an ID does not have.
    static func isUsable(_ id: String) -> Bool {
        guard let first = id.unicodeScalars.first, isPlain(first), id.count <= 128 else { return false }
        return id.unicodeScalars.allSatisfy { isPlain($0) || $0 == "." || $0 == "-" || $0 == "_" }
    }

    private static func numbered(_ base: String, isTaken: (String) -> Bool) -> String {
        guard isTaken(base) else { return base }
        var number = 2
        while isTaken("\(base)-\(number)") { number += 1 }
        return "\(base)-\(number)"
    }

    private static func isPlain(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 48...57, 65...90, 97...122: true
        default: false
        }
    }
}
