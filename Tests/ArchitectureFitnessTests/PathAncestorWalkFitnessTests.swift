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
        // Delimiters that only look like code: a string opener in a comment
        // before the walk, a closing brace in a block comment, in a string
        // after an interpolation, and in a raw string.
        #expect(functions(#"""
            // A multi-line literal opens with """.
            func h() {
                while true { url.deleteLastPathComponent() }
            }
            func i() {
                while current != stop {
                    /* } */
                    current = current.deletingLastPathComponent()
                }
            }
            func j() {
                while current != stop {
                    log("at \(name(of: "x")) }")
                    log(#"raw " quote }"#)
                    current = current.deletingLastPathComponent()
                }
            }
            """#) == ["h", "i", "j"])
        // A walk inside a block comment is not code, nested or over lines,
        // and the lines after a comment keep their numbers.
        #expect(functions("""
            /* while true { url.deleteLastPathComponent() } */
            /* outer /* inner */ while true { url.deleteLastPathComponent() } */
            func k() {
                /*
                 while true {
                     url.deleteLastPathComponent()
                 }
                 */
                let parent = url.deletingLastPathComponent()
            }
            """).isEmpty)
        #expect(Self.parentCallsInOpenEndedLoops(in: """
            /*
             a comment over three lines
             */
            func l() {
                while true { url.deleteLastPathComponent() }
            }
            """) == [Site(line: 5, function: "l")])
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
    /// Brace counting over what `code(in:)` leaves: the source without its
    /// comments and string contents. A loop body opens at the first `{` that
    /// is not inside parentheses, so a closure passed in the condition does
    /// not count as the body. The enclosing function is the nearest
    /// less-indented `func`, which this codebase's formatting makes reliable.
    static func parentCallsInOpenEndedLoops(in source: String) -> [Site] {
        let lines = code(in: source).components(separatedBy: "\n")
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

        for (index, line) in lines.enumerated() {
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
                    let depth = indent(line)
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

    /// The source with its comments and the text of its string literals
    /// removed and every line break kept, so line numbers still match.
    ///
    /// One pass that keeps the state a compiler's lexer keeps: block
    /// comments nest, a string may span lines or be raw, and what sits
    /// inside an interpolation is code again. Stripping one line at a time
    /// cannot tell a delimiter inside a comment from a real one.
    static func code(in source: String) -> String {
        enum Context {
            /// The top level, or the inside of `\( )` with its open parentheses.
            case code(parentheses: Int)
            case string(multiline: Bool, hashes: Int)
        }
        let text = Array(source.unicodeScalars)
        func at(_ position: Int) -> Unicode.Scalar? { position < text.count ? text[position] : nil }
        func hashes(_ count: Int, at position: Int) -> Bool {
            (0..<count).allSatisfy { at(position + $0) == "#" }
        }

        var output = String.UnicodeScalarView()
        var contexts: [Context] = [.code(parentheses: 0)]
        var index = 0
        while index < text.count {
            let scalar = text[index]
            switch contexts[contexts.count - 1] {
            case .code(let parentheses):
                if scalar == "/", at(index + 1) == "/" {
                    while index < text.count, text[index] != "\n" { index += 1 }
                    continue
                }
                if scalar == "/", at(index + 1) == "*" {
                    var depth = 1
                    index += 2
                    while index < text.count, depth > 0 {
                        if text[index] == "/", at(index + 1) == "*" {
                            depth += 1
                            index += 2
                        } else if text[index] == "*", at(index + 1) == "/" {
                            depth -= 1
                            index += 2
                        } else {
                            if text[index] == "\n" { output.append("\n") }
                            index += 1
                        }
                    }
                    output.append(" ")
                    continue
                }
                // A string opens with a quote, after `#`s when it is raw.
                var opening = 0
                while at(index + opening) == "#" { opening += 1 }
                if at(index + opening) == "\"" {
                    let multiline = at(index + opening + 1) == "\"" && at(index + opening + 2) == "\""
                    contexts.append(.string(multiline: multiline, hashes: opening))
                    index += opening + (multiline ? 3 : 1)
                    output.append(" ")
                    continue
                }
                if contexts.count > 1 {
                    if scalar == "(" {
                        contexts[contexts.count - 1] = .code(parentheses: parentheses + 1)
                    } else if scalar == ")" {
                        if parentheses == 1 {
                            contexts.removeLast()
                            index += 1
                            continue
                        }
                        contexts[contexts.count - 1] = .code(parentheses: parentheses - 1)
                    }
                }
                output.append(scalar)
                index += 1
            case .string(let multiline, let count):
                if scalar == "\n" {
                    output.append("\n")
                    index += 1
                    // A one-line string cannot cross a line: if this pass
                    // misread one, it loses that line and not the file.
                    if !multiline { contexts.removeLast() }
                } else if scalar == "\\", hashes(count, at: index + 1) {
                    let escaped = index + 1 + count
                    if at(escaped) == "(" {
                        contexts.append(.code(parentheses: 1))
                        index = escaped + 1
                    } else {
                        // An escaped line break is still a line break.
                        index = at(escaped) == "\n" ? escaped : escaped + 1
                    }
                } else if scalar == "\"",
                          !multiline || (at(index + 1) == "\"" && at(index + 2) == "\""),
                          hashes(count, at: index + (multiline ? 3 : 1)) {
                    contexts.removeLast()
                    index += (multiline ? 3 : 1) + count
                } else {
                    index += 1
                }
            }
        }
        return String(output)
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
