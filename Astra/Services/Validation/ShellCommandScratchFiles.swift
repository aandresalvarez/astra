import Foundation

/// Files a request names only because a command in it writes them to a
/// temporary or hidden settings folder:
///
///     Show me the output of: cd /tmp/check && echo '{}' > profiles.yml && dbt debug
///
/// What the person wants is the command's result. The file is one of its
/// steps, and it is not in the workspace, so asking for it as a deliverable
/// fails a run that did everything it was asked.
///
/// The rule is narrow on purpose. A file written anywhere else, or one the
/// request also asks for in its own words, is still owed.
enum ShellCommandScratchFiles {
    /// Lowercased names, as `TaskDeliverableExpectation` compares them.
    static func filenames(in text: String) -> Set<String> {
        var written: Set<String> = []
        var owed: Set<String> = []
        for line in text.components(separatedBy: .newlines) {
            let writes = scratchWrites(in: line)
            written.formUnion(writes.map(\.filename))
            owed.formUnion(namesAskedFor(in: line, besides: writes))
        }
        return written.subtracting(owed)
    }

    private struct Write {
        let filename: String
        let range: Range<String.Index>
    }

    private static let word = #"["']?([^\s"'`|&;<>()]+)"#

    private static func scratchWrites(in line: String) -> [Write] {
        guard line.contains(">") || line.contains("tee ") else { return [] }
        let moves = captures(of: #"(?<![\w./-])cd\s+"# + word, in: line)
        let targets = captures(of: #">>?\s*"# + word, in: line)
            + captures(of: #"(?<![\w./-])tee\s+(?:-a\s+)?"# + word, in: line)
        return targets.compactMap { target in
            let folder = moves
                .filter { $0.upperBound <= target.lowerBound }
                .reduce("") { resolve(String(line[$1]), in: $0) }
            let path = resolve(String(line[target]), in: folder)
            guard isScratch(path) else { return nil }
            return Write(filename: (path as NSString).lastPathComponent.lowercased(), range: target)
        }
    }

    /// Names the line also uses outside the command's own steps: before the
    /// first scratch write, or in a later step that saves, copies or moves
    /// the file somewhere.
    private static func namesAskedFor(in line: String, besides writes: [Write]) -> Set<String> {
        var names: Set<String> = []
        for filename in filenamesMentioned(in: line) {
            let own = writes.filter { $0.filename == filename }
            guard let first = own.map(\.range.lowerBound).min() else {
                names.insert(filename)
                continue
            }
            if line[..<first].lowercased().contains(filename) {
                names.insert(filename)
                continue
            }
            let last = own.map(\.range.upperBound).max() ?? first
            let laterSteps = String(line[last...]).lowercased().replacingOccurrences(
                of: #"&&|\|\||;|\.\s+|,\s+|\s+(?:and|then)\s+"#, with: "\n", options: .regularExpression
            )
            let keepsIt = laterSteps.components(separatedBy: .newlines).contains { step in
                step.contains(filename) && step.range(
                    of: #"\b(?:cp|mv|copy|move|write|create|build|make|generate|save|produce|keep|deliver|attach|give|send)\b"#,
                    options: .regularExpression
                ) != nil
            }
            if keepsIt { names.insert(filename) }
        }
        return names
    }

    private static func filenamesMentioned(in line: String) -> Set<String> {
        Set(captures(of: #"([A-Za-z0-9][A-Za-z0-9._-]*\.[A-Za-z0-9]+)\b"#, in: line).map { line[$0].lowercased() })
    }

    private static func resolve(_ path: String, in folder: String) -> String {
        let isRooted = path.hasPrefix("/") || path.hasPrefix("~") || path.hasPrefix("$")
        return isRooted || folder.isEmpty ? path : folder + "/" + path
    }

    private static func isScratch(_ path: String) -> Bool {
        guard !path.components(separatedBy: "/").contains("..") else { return false }
        return path.range(
            of: #"^(?:/(?:private/)?(?:var/)?tmp|/dev/shm|\$\{?TMPDIR\}?|(?:~|\$\{?HOME\}?|/root)/\.[^/]+)/."#,
            options: .regularExpression
        ) != nil
    }

    private static func captures(of pattern: String, in line: String) -> [Range<String.Index>] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: line, range: NSRange(line.startIndex..., in: line)).compactMap {
            Range($0.range(at: 1), in: line)
        }
    }
}
