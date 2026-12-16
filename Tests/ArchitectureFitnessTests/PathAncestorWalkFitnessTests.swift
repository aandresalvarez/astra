import Foundation
import Testing

/// Guards the rule behind `FilePathForm.ancestors(of:)`: code that needs the
/// folders above a path reads that list instead of asking for one parent
/// after another in an open-ended loop.
///
/// Such a loop ends only if its stop condition matches what "the parent"
/// answers at the top, and that answer is not the same everywhere. On
/// macOS 15 `URL.deletingLastPathComponent()` answers `/..` for `/`, so two
/// Git checkout lookups that stopped once a folder's parent was the folder
/// itself never returned and froze the app. Three more walks never ended for
/// an input their callers happened not to send: a package URL written without
/// its trailing slash, a relative path, an empty repository path.
///
/// The scan covers `while` and `repeat` loops. A `for` loop over a finite
/// sequence always ends, and dozens of them take the folder of one item per
/// pass, which is not a walk.
///
/// This target has no package dependencies, so it is a source scan. What the
/// list itself answers is pinned in `Tests/PathAncestorWalkTests.swift`.
@Suite("Ancestor walk fitness")
struct PathAncestorWalkFitnessTests {
    /// The one file that may build the list of folders above a path.
    private let helperFile = "ASTRACore/FilePathForm.swift"

    private let scanRoots = ["Astra", "ASTRACore", "ASTRAGitContracts/Sources", "ASTRALogging", "AppExecutable", "Tools"]

    /// Walks left as they were, by file and enclosing function, with the
    /// reason. Each one stops at `/` or at the empty string and uses
    /// `NSString`, whose answers for those two do not depend on the macOS
    /// version. Rewriting one would change what it does for a path that is
    /// relative or not standardized, in code that decides sandbox rules,
    /// provider home access, credentials or deletion.
    private let unmigrated: [String: String] = [
        "ASTRACore/WorkspacePathPresentation.swift#resolvedPath":
            "Follows symlinks to their targets between steps, so it is not one path's list of folders.",
        "Astra/Services/Git/GitCredentialContextResolver.swift#repositoryRoot":
            "Accepts a relative start path, which the list does not describe.",
        "Astra/Services/Runtime/CopilotHomeAccessCheck.swift#creationProblem":
            "Home access: reads the folder it stopped at and whether it is a directory after the loop.",
        "Astra/Services/Runtime/CopilotHomeAccessCheck.swift#hasAncestorLink":
            "Home access: accepts a configured home that is relative.",
        "Astra/Services/Runtime/ExecutionSandbox.swift#protectedWriteAncestorDenyRoots":
            "Sandbox rules: stops at the first folder outside the writable roots.",
        "Astra/Services/Runtime/ExecutionSandbox.swift#readableMetadataRoots":
            "Sandbox rules: emits each root exactly as it was written.",
        "Astra/Services/Tasks/WorkspaceDeletionCleanup.swift#pinnedFolderState":
            "Deletion safety: checks the folder exactly as it was pinned."
    ]

    @Test("No open-ended loop asks for one parent folder after another outside FilePathForm")
    func noOpenEndedLoopWalksParentFolders() throws {
        let root = repositoryRoot()
        #expect(
            FileManager.default.fileExists(atPath: root.appendingPathComponent(helperFile).path),
            "FilePathForm moved; update `helperFile` or this scan exempts nothing."
        )

        var found: [String: [Int]] = [:]
        for scanRoot in scanRoots {
            for file in try swiftFiles(under: root.appendingPathComponent(scanRoot)) {
                let relative = String(file.path.dropFirst(root.path.count + 1))
                guard relative != helperFile else { continue }
                let source = try String(contentsOf: file, encoding: .utf8)
                for site in Self.parentCallsInOpenEndedLoops(in: source) {
                    found["\(relative)#\(site.function)", default: []].append(site.line)
                }
            }
        }

        let violations = found.filter { unmigrated[$0.key] == nil }
            .map { "\($0.key) (line \($0.value.map(String.init).joined(separator: ", ")))" }
        #expect(
            violations.isEmpty,
            """
            These loops take a parent folder on each pass. Read `FilePathForm.ancestors(of:)` \
            instead: the list is finite on every macOS, whatever the parent of `/` answers, \
            and empty for a path that is not absolute: \(violations.sorted())
            """
        )

        let stale = unmigrated.keys.filter { found[$0] == nil }
        #expect(
            stale.isEmpty,
            "These walks are gone or renamed; remove them from `unmigrated`: \(stale.sorted())"
        )
    }

    /// The scan is text-based, so it is only worth what it catches. Rebuild
    /// each shape it was written for: if a later edit stops recognising one,
    /// the guard above has gone quiet without failing.
    @Test("The scan recognises every walk shape it was written to catch")
    func theScanRecognisesEveryWalkShape() {
        func functions(_ source: String) -> [String] {
            Self.parentCallsInOpenEndedLoops(in: source).map(\.function)
        }

        // The Git checkout walk that froze on macOS 15.
        #expect(functions("""
            func worktreeRoot() -> String? {
                var candidate = start
                while true {
                    let parent = candidate.deletingLastPathComponent()
                    guard parent.path != candidate.path else { return nil }
                    candidate = parent
                }
            }
            """) == ["worktreeRoot"])
        // The mutating form, and the `NSString` one.
        #expect(functions("""
            func close() {
                while directory != packageDirectory {
                    directory.deleteLastPathComponent()
                }
            }
            func crosses() {
                while current.count > repository.count {
                    current = (current as NSString).deletingLastPathComponent
                }
            }
            """) == ["close", "crosses"])
        // In the condition, after a closure argument, and in `repeat`.
        #expect(functions("""
            func a() {
                while url.deletingLastPathComponent().path != "/", !names.contains(where: { $0 == url.path }) {
                    url = next(url)
                }
            }
            func b() {
                repeat {
                    url.deleteLastPathComponent()
                } while !exists(url)
            }
            func c() {
                repeat { step() } while url.deletingLastPathComponent() != stop
            }
            """) == ["a", "b", "c"])
        // A `repeat` condition wrapped over several lines: in parentheses,
        // after an operator, before one, and in a trailing closure.
        #expect(functions("""
            func d() {
                repeat { step() } while (
                    url.deletingLastPathComponent() != stop
                )
            }
            func e() {
                repeat { step() } while !done &&
                    url.deletingLastPathComponent() != stop
            }
            func f() {
                repeat {
                    step()
                } while !done
                    // still the condition
                    && url.deletingLastPathComponent() != stop
            }
            func g() {
                repeat { step() } while folders.contains {
                    $0.deletingLastPathComponent() == stop
                }
            }
            """) == ["d", "e", "f", "g"])
        // A loop nested in a `for`, and a call nested below the loop.
        #expect(functions("""
            func roots() {
                for root in roots {
                    var current = root
                    while current != "/" {
                        if keep(current) {
                            current = (current as NSString).deletingLastPathComponent
                        }
                    }
                }
            }
            """) == ["roots"])

        // …and what must stay clean: one parent outside a loop, the folder of
        // each item of a finite sequence, a call after the loop has closed,
        // and words in comments or strings.
        #expect(functions("""
            func folder(of file: URL) -> URL { file.deletingLastPathComponent() }
            func folders() -> [String] {
                var result: [String] = []
                for file in files {
                    result.append((file as NSString).deletingLastPathComponent)
                }
                for _ in 0..<8 {
                    current = (current as NSString).deletingLastPathComponent
                }
                while let next = queue.popLast() { visit(next) }
                let parent = url.deletingLastPathComponent()
                repeat { step() } while !done
                let grandparent = parent.deletingLastPathComponent()
                repeat { step() } while (
                    !done
                )
                let third = grandparent.deletingLastPathComponent()
                // while true { url.deleteLastPathComponent() }
                log("while walking { deletingLastPathComponent }")
                let text = \"\"\"
                    while x { deletingLastPathComponent }
                    \"\"\"
                return result
            }
            """).isEmpty)
        #expect(functions("for path in FilePathForm.ancestors(of: start) { visit(path) }").isEmpty)
    }

    struct Site: Equatable {
        let line: Int
        let function: String
    }

    /// Calls of `deletingLastPathComponent` or `deleteLastPathComponent`
    /// inside the condition or the body of a `while` or `repeat` loop.
    ///
    /// Brace counting over the code with comments and string contents
    /// removed. A loop body opens at the first `{` that is not inside
    /// parentheses, so a closure passed in the condition does not count as
    /// the body. The enclosing function is the nearest less-indented `func`,
    /// which this codebase's formatting makes reliable.
    static func parentCallsInOpenEndedLoops(in source: String) -> [Site] {
        let lines = source.components(separatedBy: "\n")
        func indent(_ line: String) -> Int { line.prefix { $0 == " " }.count }
        let token = try! NSRegularExpression(
            pattern: #"\b(?:while|repeat)\b|[{}()]|\b(?:deletingLastPathComponent|deleteLastPathComponent)\b"#
        )

        var sites: [Site] = []
        var braces = 0
        var parentheses = 0
        /// Brace depth of each open loop body, and whether it is a `repeat`.
        var loops: [(depth: Int, isRepeat: Bool)] = []
        /// A loop keyword whose body has not opened yet.
        var pending: (isRepeat: Bool, parentheses: Int)?
        /// A `repeat` body just closed: the next `while` is its condition.
        var awaitsRepeatCondition = false
        /// The depths at that `while`, kept until its condition ends. The
        /// condition may wrap over several lines, and nothing closes it the
        /// way a brace closes a body.
        var repeatCondition: (parentheses: Int, braces: Int)?
        var previousCode = ""
        var inMultilineString = false

        for (index, rawLine) in lines.enumerated() {
            // Keep only what is outside a multi-line string literal.
            var outside = ""
            for (part, text) in rawLine.components(separatedBy: "\"\"\"").enumerated() {
                if part > 0 { inMultilineString.toggle() }
                if !inMultilineString { outside += text }
            }
            let line = Self.code(in: outside)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // A blank or comment-only line neither ends nor continues it.
            if !trimmed.isEmpty {
                if let start = repeatCondition, parentheses <= start.parentheses, braces <= start.braces,
                   !Self.continuesExpression(from: previousCode, to: trimmed) {
                    repeatCondition = nil
                }
                previousCode = trimmed
            }

            let range = NSRange(line.startIndex..., in: line)
            for match in token.matches(in: line, range: range) {
                let text = (line as NSString).substring(with: match.range)
                switch text {
                case "while" where awaitsRepeatCondition:
                    awaitsRepeatCondition = false
                    repeatCondition = (parentheses, braces)
                case "while", "repeat":
                    pending = (text == "repeat", parentheses)
                case "(":
                    parentheses += 1
                case ")":
                    parentheses -= 1
                case "{":
                    braces += 1
                    if let opening = pending, opening.parentheses == parentheses {
                        loops.append((braces, opening.isRepeat))
                        pending = nil
                    }
                case "}":
                    if let last = loops.last, last.depth == braces {
                        loops.removeLast()
                        awaitsRepeatCondition = last.isRepeat
                    }
                    braces -= 1
                default:
                    guard !loops.isEmpty || pending != nil || repeatCondition != nil else { continue }
                    let depth = indent(rawLine)
                    let declaration = (0...index).reversed().first {
                        indent(lines[$0]) < depth && lines[$0].range(of: #"\bfunc\s+\w+"#, options: .regularExpression) != nil
                    }.map { lines[$0] } ?? ""
                    let name = declaration.range(of: #"func\s+\w+"#, options: .regularExpression)
                        .map { String(declaration[$0].dropFirst(4)).trimmingCharacters(in: .whitespaces) } ?? "?"
                    sites.append(Site(line: index + 1, function: name))
                }
            }
        }
        return sites
    }

    /// Whether an expression that reached the end of `previous` goes on in
    /// `next`: the first ends in an operator, a comma or an opening bracket,
    /// or the second starts with one. When in doubt it answers yes, so a
    /// line too many is read as part of a condition, never a line too few.
    private static func continuesExpression(from previous: String, to next: String) -> Bool {
        let trailing: Set<Character> = ["&", "|", ",", "(", "[", "=", "<", ">", "+", "-", "*", "/", "?", ":", "."]
        let leading: Set<Character> = ["&", "|", ",", ")", "]", "=", "<", ">", "+", "-", "*", "/", "?", ":", "."]
        return previous.last.map(trailing.contains) == true || next.first.map(leading.contains) == true
    }

    /// One line with its `//` comment and the contents of its string
    /// literals removed.
    private static func code(in line: String) -> String {
        var result = ""
        var inString = false
        var skipNext = false
        var previous: Character?
        for character in line {
            defer { previous = character }
            if skipNext {
                skipNext = false
                continue
            }
            if inString {
                if character == "\\" { skipNext = true } else if character == "\"" { inString = false }
                continue
            }
            if character == "\"" {
                inString = true
                continue
            }
            if character == "/", previous == "/" {
                result.removeLast()
                break
            }
            result.append(character)
        }
        return result
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func swiftFiles(under root: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }
        return try enumerator.compactMap { item in
            guard let url = item as? URL, url.pathExtension == "swift" else { return nil }
            return try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true ? url : nil
        }
    }
}
