import Foundation

/// Why a server could not say what it can do.
enum MCPServerProblem: Error, Equatable {
    case notReadable
    case shellSigns
    case quotationMarks
    /// A key in the arguments, in the address, or in what ASTRA would leave out.
    case keyInCommand
    case keyInAddress
    case headers
    case severalServers(Int)
    case wholePath(String)
    case notSafe(String)
    case notSecure
    case blocked(String)
    case programMissing(String)
    case notStarted(String)
    /// It stopped before it answered. With the line that says most about it.
    case ended(String?)
    /// It said nothing in time. With what it wrote to its errors meanwhile.
    case noAnswer(String?)
    /// npm, uv or Docker could not get it or start it, so the server itself
    /// never ran.
    case starterFailed(String)
    case notAServer
    case olderConnection
    case noTools
    case tooMuch
    case says(String)
    case status(Int)
    case movedTo(String)
    case hostNotFound(String)
    case hostSilent(String)
    case hostNotTrusted(String)
    case offline
    /// It answers, and asks for a key or a sign-in first.
    case needsSignIn

    var sentence: String {
        switch self {
        case .notReadable: "ASTRA cannot read this. Give the address of the server, or the command that starts it."
        case .shellSigns: "Give one command, without signs of the shell such as | and &."
        case .quotationMarks: "Write the command without quotation marks, or paste the JSON of the server."
        case .keyInCommand:
            "A key is written in this command, and ASTRA would save it as plain text. "
                + "Put it in “env” in the JSON of the server instead."
        case .keyInAddress:
            "A key is written in this address, and ASTRA cannot keep a key in an address. Give the address without it."
        case .headers: "This JSON has “headers”, and ASTRA cannot send them to a server. Take them out, and check again."
        case .severalServers(let count): "This text has \(count) servers. Add them one at a time."
        case .wholePath(let command): "Write the whole path of \(command)."
        case .notSafe(let reason): "ASTRA does not start this command: \(reason)."
        case .notSecure: "The address must start with https."
        case .blocked(let reason): reason
        case .programMissing(let command): "\(command) is not on this Mac."
        case .notStarted(let command): "\(command) could not be started."
        case .ended(let line?): "The server stopped before it answered. Its last words: “\(line)”"
        case .ended(nil): "The server stopped before it answered."
        case .starterFailed(let line): "The server could not be started: “\(line)”"
        case .noAnswer: "The server did not answer in time."
        case .notAServer: "This is not an MCP server."
        case .olderConnection: "This server uses an older way to connect (SSE), which ASTRA cannot check."
        case .noTools: "The server answers, but it has no tools for tasks."
        case .tooMuch: "The server sent more than ASTRA reads."
        case .says(let line): "The server answered with an error: “\(line)”"
        case .status(let code): "The server answered with an error (HTTP \(code))."
        case .movedTo(let host): "This address leads to \(host). Use the address there, if you trust it."
        case .hostNotFound(let host): "ASTRA did not find \(host). Check the address."
        case .hostSilent(let host): "\(host) does not answer. Check the address."
        case .hostNotTrusted(let host): "ASTRA cannot make a secure connection to \(host)."
        case .offline: "This Mac is not connected to the internet."
        case .needsSignIn: "The server asks for a sign-in."
        }
    }
}

enum MCPServerCheckWords {
    /// Kept with a capability that was added before anybody signed in.
    static let signInGuide =
        "This server asks for a key or a sign-in. ASTRA has not seen its tools yet: tasks can use them after that."
}

/// Text that a server gives about itself comes from outside. It becomes one
/// line, with a limit, and without signs that nobody can see.
enum MCPServerText {
    static let nameLimit = 80
    static let lineLimit = 160
    static let toolLimit = 120
    static let messageLimit = 200

    static func oneLine(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        // Enough for the limit, whatever the length of what came.
        let start = String(String.UnicodeScalarView(text.unicodeScalars.prefix(limit * 20)))
        let line = visible(start).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty else { return nil }
        guard line.count > limit else { return line }
        return line.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The first sentence, when it is short and plain enough for a list.
    static func firstSentence(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), let first = text.first,
              !"#<`-*|[{".contains(first) else { return nil }
        let start = String(text.prefix(lineLimit * 4))
        var sentence: String?
        start.enumerateSubstrings(in: start.startIndex..., options: .bySentences) { found, _, _, stop in
            sentence = found
            stop = true
        }
        guard let line = oneLine(sentence, limit: lineLimit * 2), line.count <= lineLimit else { return nil }
        return line
    }

    /// The line of what a program wrote to its errors that says most. Many end
    /// with a stack or with the place of a log.
    static func tellingLine(_ output: String) -> String? {
        let lines = output.split(whereSeparator: \.isNewline)
            .compactMap { oneLine(withoutColors(String($0)), limit: messageLimit) }
            .filter { !isNoise($0) }
        let npm = lines.filter { $0.hasPrefix("npm error ") || $0.hasPrefix("npm ERR! ") }
        return npm.first { !$0.contains(" code ") }
            ?? lines.last { $0.localizedCaseInsensitiveContains("error") }
            ?? lines.last
    }

    private static func isNoise(_ line: String) -> Bool {
        line.hasPrefix("at ") || line.hasPrefix("Node.js v") || line.contains("complete log of this run")
            || !line.contains { $0.isLetter }
    }

    private static func withoutColors(_ line: String) -> String {
        line.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
    }

    // MARK: - Hidden signs

    /// The text as somebody sees it, with its lines. Signs that turn, hide or
    /// smuggle text are gone, so nobody approves what they cannot read.
    static func visible(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var seen = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            if isJoiner(scalar) {
                // Between two signs it makes one emoji of them, or the right
                // letters of a word. Anywhere else it is only hidden.
                guard index > 0, index + 1 < scalars.count,
                      isSeen(scalars[index - 1]), isSeen(scalars[index + 1]) else { continue }
                seen.append(scalar)
            } else if scalar.properties.generalCategory == .control {
                seen.append(scalar == "\n" || scalar == "\r" ? scalar : " ")
            } else if !isHidden(scalar) {
                seen.append(scalar)
            }
        }
        return String(seen)
    }

    private static func isJoiner(_ scalar: Unicode.Scalar) -> Bool { scalar.value == 0x200C || scalar.value == 0x200D }

    private static func isSeen(_ scalar: Unicode.Scalar) -> Bool {
        !isHidden(scalar) && !scalar.properties.isWhitespace && scalar.properties.generalCategory != .control
    }

    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        // They choose between the two looks of a sign, such as ❤︎ and ❤️.
        if scalar.value == 0xFE0E || scalar.value == 0xFE0F { return false }
        return scalar.properties.generalCategory == .format || scalar.properties.isDefaultIgnorableCodePoint
    }

    // MARK: - The programs that start a server

    /// The line with which npm, uv or Docker said that they could not get or
    /// start the server. Nil when the server itself ran, or nobody knows.
    static func starterLine(_ output: String) -> String? {
        let lines = output.split(whereSeparator: \.isNewline)
            .compactMap { oneLine(withoutColors(String($0)), limit: messageLimit) }
        return npmLine(lines) ?? uvLine(lines) ?? dockerLine(lines)
    }

    private static func npmLine(_ lines: [String]) -> String? {
        let errors = lines.filter { $0.hasPrefix("npm error ") || $0.hasPrefix("npm ERR! ") }
        // npx found the package, and no program in it.
        guard !errors.isEmpty else { return lines.first { $0.hasPrefix("sh: ") && $0.hasSuffix("not found") } }
        // A script that npm started and that failed is the server.
        guard !errors.contains(where: { $0.contains("Lifecycle script") || $0.contains("ELIFECYCLE") }) else { return nil }
        return errors.first { !$0.contains(" code ") && !isNoise($0) } ?? errors.first
    }

    private static let uvStarts = [
        "resolve", "fetch", "download", "spawn", "prepare", "build", "install", "extract", "unzip", "query"
    ].map { "error: Failed to \($0)" } + ["× ", "error: No interpreter found", "An executable named "]

    private static func uvLine(_ lines: [String]) -> String? {
        guard let start = lines.first(where: { line in uvStarts.contains { line.hasPrefix($0) } }) else { return nil }
        // The reason stands under it, behind an arrow.
        let reason = lines.first { $0.hasPrefix("╰─▶ ") || $0.hasPrefix("├─▶ ") }.map { String($0.dropFirst(4)) }
        return reason ?? (start.hasPrefix("× ") ? String(start.dropFirst(2)) : start)
    }

    private static let dockerParts = [
        "error response from daemon", "cannot connect to the docker daemon", "failed to connect to the docker api",
        "error during connect", "permission denied while trying to connect to the docker"
    ]

    private static func dockerLine(_ lines: [String]) -> String? {
        if let line = lines.first(where: { line in
            line.hasPrefix("docker: ") || dockerParts.contains { line.lowercased().contains($0) }
        }) { return line }
        // It says this also before it gets an image, and then says that it did.
        guard !lines.contains(where: { $0.hasPrefix("Status: ") }) else { return nil }
        return lines.first { $0.hasPrefix("Unable to find image ") }
    }
}
