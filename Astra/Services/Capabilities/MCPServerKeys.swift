import Foundation
import ASTRACore

/// Finds a key that somebody wrote where ASTRA would keep it as plain text: in
/// the arguments of a program, or in the address of a server. The definition of
/// a capability is a file that people also give to others.
///
/// It goes by the name in front of a value, and by the look of a value only for
/// the kinds of keys that everybody knows. `--port 8080`, `--tokenizer fast` and
/// a package with "token" in its name are no keys, and neither is a reference
/// such as `${API_TOKEN}`.
enum MCPServerKeys {
    static func isIn(arguments: [String]) -> Bool {
        let words = arguments.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’ \t\n")) }
        return words.indices.contains { index in
            isKey(words[index], before: index + 1 < words.count ? words[index + 1] : nil)
        }
    }

    /// In the part for a user, or as a value behind "?" or "#".
    static func isIn(address: String) -> Bool {
        if isWellKnown(address) { return true }
        guard let parts = URLComponents(string: address) else { return false }
        if let password = parts.password, isWritten(password, from: 1) { return true }
        // Only on the web a user without a password is a token. A database and
        // SSH just have users.
        let isWeb = parts.scheme?.lowercased().contains("http") == true
        if isWeb, let user = parts.user, user != "git", isWritten(user, from: 1) { return true }
        var fragment = URLComponents()
        fragment.percentEncodedQuery = parts.percentEncodedFragment
        let values = (parts.queryItems ?? []) + (fragment.queryItems ?? [])
        return values.contains { isKey($0.value ?? "", named: $0.name) }
    }

    /// The headers of a server in pasted JSON. ASTRA has no place for them, and
    /// without a word they would only be gone.
    static func hasHeaders(json: String) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let servers = object["mcpServers"] as? [String: Any] else { return false }
        return servers.values.contains { server in
            guard let server = server as? [String: Any] else { return false }
            return server.contains { name, value in
                name.lowercased() == "headers" && (value as? [String: Any])?.isEmpty == false
            }
        }
    }

    // MARK: - One word

    private static func isKey(_ word: String, before next: String?) -> Bool {
        if isWellKnown(word) { return true }
        if word.hasPrefix("{") || word.hasPrefix("[") { return isIn(json: word) }
        // The first sign tells what the word is: "Authorization: Basic abc=" is a
        // header, and "--url=https://…" is an address with a name.
        let sign = word.firstIndex { $0 == "=" || $0 == ":" }
        if let sign {
            let name = word[..<sign]
            let value = String(word[word.index(after: sign)...])
            if word[sign] == ":" {
                if value.hasPrefix("//") { return isIn(address: word) }
                return isName(name) && isHeaderKey(value, named: String(name), before: next)
            }
            // "token-mcp==1.2.0" is a package with its version.
            if value.hasPrefix("=") { return false }
            return (isName(name) && isKey(value, named: String(name))) || isKey(value, before: next)
        }
        if let value = withoutScheme(word), value.isEmpty { return next.map(looksRandom) ?? false }
        if let value = withoutScheme(word) { return looksRandom(value) }
        // A switch has its value behind it, unless another switch comes.
        guard word.hasPrefix("-"), let next, !next.hasPrefix("-"), !next.contains("://") else { return false }
        return isKey(next, named: word)
    }

    /// `Authorization: Bearer …`, also when the space cut it in two.
    private static func isHeaderKey(_ text: String, named name: String, before next: String?) -> Bool {
        let rest = withoutScheme(text) ?? text.trimmingCharacters(in: .whitespaces)
        let value = rest.isEmpty ? next ?? "" : rest
        guard isKey(value, named: name) else { return false }
        // "token-tool:latest" is the image of a container with its version.
        let words = words(of: name)
        let isHeader = words.first == "x" || words.contains("api") || ["authorization", "cookie"].contains(words.last)
        return isHeader || text.first?.isWhitespace == true || looksRandom(value)
    }

    /// What stands behind "Bearer". Nil when it does not start with such a word.
    private static func withoutScheme(_ value: String) -> String? {
        let words = value.split(whereSeparator: \.isWhitespace)
        guard let first = words.first, ["bearer", "basic"].contains(first.lowercased()) else { return nil }
        return words.dropFirst().joined(separator: " ")
    }

    private static func isName(_ name: Substring) -> Bool {
        !name.isEmpty && name.allSatisfy { ($0.isASCII && $0.isLetter) || $0.isNumber || "-_.".contains($0) }
    }

    private static func isIn(json: String) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) else { return false }
        return isIn(object)
    }

    private static func isIn(_ object: Any) -> Bool {
        if let values = object as? [String: Any] {
            return values.contains { name, value in
                if let text = value as? String { return isKey(text, named: name) || isKey(text, before: nil) }
                return isIn(value)
            }
        }
        guard let values = object as? [Any] else { return (object as? String).map { isKey($0, before: nil) } ?? false }
        return values.contains(where: isIn)
    }

    // MARK: - Names

    private enum Meaning { case none, maybe, key }

    private static func isKey(_ value: String, named name: String) -> Bool {
        switch meaning(of: name) {
        case .none: false
        case .maybe: looksRandom(value) || isUserAndPassword(value)
        case .key: isWritten(value, from: RunSecretRedaction.minimumSecretLength)
        }
    }

    private static let secrets: Set<String> = [
        "token", "secret", "password", "passwd", "passphrase", "pwd", "credential", "credentials", "authorization", "cookie"
    ]
    /// Written together: `apikey`, `githubtoken`.
    private static let secretEndings = ["token", "secret", "password", "apikey", "accesskey", "secretkey", "privatekey"]
    /// Words that also name something else, so the value decides.
    private static let unclear: Set<String> = ["auth", "pass", "pat", "sig", "signature", "bearer"]
    /// `--no-auth`, `--use-token`: a switch has no value.
    private static let switches: Set<String> = [
        "no", "skip", "disable", "enable", "use", "with", "without", "require", "allow", "show", "list", "has", "is"
    ]
    /// `--token-file`, `--auth-mode`, `--key-id`: something about a key.
    private static let details: Set<String> = [
        "file", "files", "path", "dir", "directory", "folder", "url", "uri", "endpoint", "host", "port", "server", "mode",
        "type", "kind", "method", "name", "names", "id", "ids", "limit", "limits", "count", "size", "length", "budget",
        "ttl", "timeout", "expiry", "scope", "scopes", "provider", "prompt", "env", "var", "header", "format", "location",
        "store", "cache", "issuer", "audience", "callback", "algorithm", "strategy", "field", "prefix", "helper",
        "stdin", "jar"
    ]
    /// `--stop-token`, `page_token`, `--sort-key`.
    private static let otherKinds: Set<String> = [
        "stop", "start", "end", "pad", "eos", "bos", "unk", "mask", "max", "min", "per", "page", "next", "cursor",
        "project", "public", "sort", "primary", "partition", "foreign", "group", "object", "row", "join", "index", "order"
    ]

    private static func meaning(of name: String) -> Meaning {
        let words = words(of: name)
        guard let first = words.first, let last = words.last, !details.contains(last),
              words.count == 1 || !switches.contains(first) else { return .none }
        if let index = words.firstIndex(where: isSecret) {
            return index > 0 && otherKinds.contains(words[index - 1]) ? .none : .key
        }
        if let index = words.firstIndex(of: "key") {
            // Alone it is also the key of a list.
            guard index > 0 else { return .maybe }
            // The app knows more names that are no keys, such as KEY_ID.
            let isKnown = RunSecretRedaction.isSecretKey(words.joined(separator: "_"))
            return isKnown && !otherKinds.contains(words[index - 1]) ? .key : .none
        }
        return words.contains(where: unclear.contains) ? .maybe : .none
    }

    private static func isSecret(_ word: String) -> Bool {
        secrets.contains(word) || secretEndings.contains { word.hasSuffix($0) }
    }

    /// `--accessToken` and `ACCESS_TOKEN` → access, token.
    private static func words(of name: String) -> [String] {
        var spaced = ""
        var previous: Character?
        for character in name {
            if character.isUppercase, previous?.isLowercase == true { spaced.append(" ") }
            spaced.append(character.isLetter || character.isNumber ? character : " ")
            previous = character
        }
        return spaced.lowercased().split(separator: " ").map(String.init)
    }

    // MARK: - Values

    private static let plainValues: Set<String> = [
        "true", "false", "none", "null", "auto", "default", "required", "optional", "bearer", "basic", "oauth", "oauth2",
        "token", "apikey", "api-key", "api_key", "password", "stdin", "prompt", "keychain"
    ]
    private static let references = ["$", "%", "<", "{{", "env:", "op://", "vault:"]

    /// Something that is written out, and not a word about it, a reference to it
    /// or the file that has it.
    private static func isWritten(_ value: String, from minimum: Int) -> Bool {
        let value = value.trimmingCharacters(in: .whitespaces)
        guard value.count >= minimum, !value.contains("${"), !plainValues.contains(value.lowercased()),
              !references.contains(where: { value.lowercased().hasPrefix($0) }) else { return false }
        return !isPath(value)
    }

    private static func isPath(_ value: String) -> Bool {
        if ["~/", "./", "../"].contains(where: { value.hasPrefix($0) }) { return true }
        guard value.hasPrefix("/") else { return false }
        let path = value as NSString
        let start = path.pathComponents.dropFirst().first ?? ""
        return (1...10).contains(path.pathExtension.count)
            || ["Users", "Volumes", "Library", "Applications", "private", "etc", "var", "opt", "usr", "run", "home", "tmp"].contains(start)
    }

    /// Long, of one piece, and with letters and digits mixed.
    private static func looksRandom(_ value: String) -> Bool {
        guard value.count >= 12, isWritten(value, from: 12), value.contains(where: \.isNumber) else { return false }
        return value.contains(where: \.isLetter)
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-+=.~/".contains($0)) }
    }

    private static func isUserAndPassword(_ value: String) -> Bool {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && !value.contains("/") && isWritten(String(parts[1]), from: 1)
    }

    /// The kinds of keys that show what they are.
    private static func isWellKnown(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return FeedbackEvidenceSanitizer.knownKeys.matches(in: text, range: range).contains { match in
            guard let found = Range(match.range, in: text) else { return false }
            let key = text[found]
            // "sk-" also starts names: "sk-learning-server" is a package.
            guard key.lowercased().hasPrefix("sk-") else { return true }
            let digits = key.filter(\.isNumber).count
            return key.count >= 20 && (digits > 2 || (digits > 0 && key.contains(where: \.isUppercase)))
        }
    }
}
