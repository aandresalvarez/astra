import Foundation
import Testing

/// Guards the rule behind `StoredModelID`: an identifier that has been through
/// JSON is held as one, never as a bare `PersistentIdentifier`.
///
/// On macOS 15 an identifier read back from JSON is not `==` to the live one of
/// the same row, so a task did not recognise the request it had just saved and
/// never started. CI runs a newer macOS, where that comparison is true, so no
/// test there can catch a new one. The type can: comparing it with a live
/// identifier does not compile. This scan keeps saved types from going around it.
@Suite("Stored model identifier fitness")
struct StoredModelIDFitnessTests {
    /// The one file that may decode an identifier.
    private let owner = "Astra/Models/StoredModelID.swift"
    private let scanRoots = ["Astra", "ASTRACore", "AppExecutable", "Tools"]

    @Test("No decodable type holds a bare PersistentIdentifier")
    func decodableTypesHoldStoredIdentifiers() throws {
        let root = repositoryRoot()
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(owner).path),
                "StoredModelID moved; update `owner` or this scan exempts nothing.")
        var violations: [String] = []
        for scanRoot in scanRoots {
            for file in swiftFiles(under: root.appendingPathComponent(scanRoot)) {
                let relative = String(file.path.dropFirst(root.path.count + 1))
                guard relative != owner else { continue }
                let source = try String(contentsOf: file, encoding: .utf8)
                violations += Self.violations(in: source).map { "\(relative): \($0)" }
            }
        }
        #expect(violations.isEmpty, "Use `StoredModelID` for an identifier that is saved: \(violations.sorted())")
    }

    /// The scan is text-based, so rebuild each shape it exists to catch.
    @Test("The scan recognises the shapes it was written to catch")
    func theScanRecognisesEachShape() {
        #expect(Self.violations(in: """
            struct Receipt: Codable, Equatable {
                var taskOwnerID: PersistentIdentifier? = nil
            }
            """) == ["Receipt.taskOwnerID"])
        #expect(Self.violations(in: """
            public struct Header:
                Sendable, Decodable {
                enum State: String { case on }
                let owners: [PersistentIdentifier]
            }
            """) == ["Header.owners"])
        #expect(Self.violations(in: "let id = try JSONDecoder().decode(PersistentIdentifier.self, from: data)")
            == ["decodes a bare identifier"])
        #expect(Self.violations(in: "let ids = try? values.decodeIfPresent([PersistentIdentifier].self, forKey: .ids)")
            == ["decodes a bare identifier"])
        #expect(Self.violations(in: "enum Owner: Codable { case task(PersistentIdentifier) }") == ["Owner.task"])
        #expect(Self.violations(in: "guard record.owner?.lookupID == task.persistentModelID else { return }")
            == ["compares lookupID"])
        #expect(Self.violations(in: "tasks.first { $0.persistentModelID == owner.lookupID }") == ["compares lookupID"])
        // Never read back, and a plain type nested in a decodable one.
        #expect(Self.violations(in: """
            struct Key: Hashable, Encodable { let owner: PersistentIdentifier }
            struct Saved: Codable {
                struct Live { let owner: PersistentIdentifier }
                let owner: StoredModelID
                func matches(_ id: PersistentIdentifier) -> Bool { StoredModelID(id) == owner }
            }
            """).isEmpty)
    }

    static func violations(in source: String) -> [String] {
        guard source.contains("PersistentIdentifier") || source.contains("lookupID") else { return [] }
        var found: [String] = []
        func matches(_ pattern: String) -> Bool { source.range(of: pattern, options: .regularExpression) != nil }
        if matches(#"\bdecode(IfPresent)?\(\s*\[?PersistentIdentifier\]?\.self"#) { found.append("decodes a bare identifier") }
        if matches(#"\blookupID\s*[=!]=|[=!]=\s*[\w.?!$]*\blookupID\b"#) { found.append("compares lookupID") }
        let header = try! NSRegularExpression(
            pattern: #"\b(?:struct|class|enum|actor)\s+(\w+)[^{}]*?:[^{}]*?\b(?:Codable|Decodable)\b[^{}]*\{"#)
        let property = try! NSRegularExpression(
            pattern: #"\b(?:(?:let|var)\s+(\w+)\s*:|case\s+(\w+)\()\s*[^=\n{]*\bPersistentIdentifier\b"#)
        let text = source as NSString
        for match in header.matches(in: source, range: NSRange(location: 0, length: text.length)) {
            let name = text.substring(with: match.range(at: 1))
            let members = ownMembers(of: text.substring(from: match.range.upperBound))
            for field in property.matches(in: members, range: NSRange(location: 0, length: (members as NSString).length)) {
                let member = field.range(at: 1).location == NSNotFound ? field.range(at: 2) : field.range(at: 1)
                found.append("\(name).\((members as NSString).substring(with: member))")
            }
        }
        return found
    }

    /// What a type declares directly: its body without any nested braces.
    private static func ownMembers(of body: String) -> String {
        var depth = 1
        var result = ""
        for character in body {
            if character == "{" { depth += 1 }
            if character == "}" { depth -= 1 }
            if depth == 0 { break }
            if depth == 1 { result.append(character) }
        }
        return result
    }

    private func swiftFiles(under directory: URL) -> [URL] {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        return (files?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "swift" }
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
}
