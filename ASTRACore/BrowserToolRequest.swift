import Foundation

/// What `astra-browser` asks the page to do for the words of one command.
///
/// The tool sends it, and ASTRA makes the same one from the words that the
/// person approved (`BrowserChangeKey`). So nothing else may decide what is in it:
/// no setting of the tool and nothing of the page.
public struct BrowserToolRequest {
    public let method: String
    public let path: String
    public let queryItems: [URLQueryItem]
    public let body: Data?

    private init(
        method: String, path: String, queryItems: [URLQueryItem] = [], object: [String: Any]? = nil, rawJSON: String? = nil
    ) throws {
        self.method = method
        self.path = path
        self.queryItems = queryItems
        // Sorted, so the same words always give the same bytes.
        body = try object.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) } ?? rawJSON.map { Data($0.utf8) }
    }

    /// Nil when the words ask for help. `readFile` gives the text of a file that
    /// the words name.
    public static func make(
        for arguments: [String], readFile: (String) -> String?
    ) throws -> BrowserToolRequest? {
        let sanitizedArguments = try BrowserToolCommandParser.sanitizedArguments(arguments)
        guard let command = sanitizedArguments.first else { return nil }
        var args = BrowserToolArgumentCursor(Array(sanitizedArguments.dropFirst()))

        switch command.lowercased() {
        case "help", "--help", "-h":
            return nil
        case "health":
            return try BrowserToolRequest(method: "GET", path: "/health")
        case "actions":
            return try BrowserToolRequest(method: "GET", path: "/actions")
        case "trace":
            let items = args.contains("--full")
                ? [URLQueryItem(name: "full", value: "true")]
                : []
            return try BrowserToolRequest(method: "GET", path: "/trace", queryItems: items)
        case "benchmark":
            var items: [URLQueryItem] = []
            if let suite = args.value(after: "--suite"), !suite.isEmpty {
                items.append(URLQueryItem(name: "suite", value: suite))
            }
            if args.contains("--definition-only") {
                items.append(URLQueryItem(name: "run", value: "false"))
            }
            return try BrowserToolRequest(method: "GET", path: "/benchmark", queryItems: items)
        case "analyze", "analyse":
            var items: [URLQueryItem] = []
            if args.contains("--v2") {
                items.append(URLQueryItem(name: "v2", value: "true"))
            }
            if let version = args.value(after: "--version") ?? args.value(after: "--analysis-version") {
                items.append(URLQueryItem(name: "version", value: version))
            }
            if args.contains("--full") {
                items.append(URLQueryItem(name: "full", value: "true"))
            }
            if args.contains("--debug") {
                items.append(URLQueryItem(name: "debug", value: "true"))
            }
            if let limit = args.value(after: "--limit") {
                items.append(URLQueryItem(name: "limit", value: limit))
            }
            if let query = args.value(after: "--query") ?? args.value(after: "--label") ?? args.value(after: "--text") ?? args.remainingText() {
                items.append(URLQueryItem(name: "query", value: query))
            }
            return try BrowserToolRequest(method: "GET", path: "/analyze", queryItems: items)
        case "preflight":
            guard let analysisID = args.value(after: "--analysis") ?? args.value(after: "--analysis-id"),
                  let controlID = args.value(after: "--control") ?? args.value(after: "--control-id") else {
                throw BrowserToolArgumentError.invalid("preflight requires --analysis and --control")
            }
            let action = args.value(after: "--action") ?? args.value(after: "--kind") ?? "click"
            return try BrowserToolRequest(method: "POST", path: "/preflight", object: [
                "analysisID": analysisID,
                "controlID": controlID,
                "action": action,
                "allowDangerous": false
            ])
        case "snapshot":
            let mode = args.value(after: "--mode") ?? "summary"
            let query = args.value(after: "--query")
            let limit = args.value(after: "--limit")
            var items = [URLQueryItem(name: "mode", value: mode)]
            if let query, !query.isEmpty {
                items.append(URLQueryItem(name: "query", value: query))
            }
            if let limit, !limit.isEmpty {
                items.append(URLQueryItem(name: "limit", value: limit))
            }
            return try BrowserToolRequest(method: "GET", path: "/snapshot", queryItems: items)
        case "page", "read":
            let query = args.value(after: "--query")
            let limit = args.value(after: "--limit") ?? "2000"
            var items = [
                URLQueryItem(name: "mode", value: "text"),
                URLQueryItem(name: "limit", value: limit)
            ]
            if let query, !query.isEmpty {
                items.append(URLQueryItem(name: "query", value: query))
            }
            return try BrowserToolRequest(method: "GET", path: "/snapshot", queryItems: items)
        case "read-page", "readpage", "page-read", "pageread":
            let format = args.value(after: "--format") ?? "text"
            let limit = args.value(after: "--limit")
            let chunkSize = args.value(after: "--chunk-size") ?? args.value(after: "--chunk")
            var items = [URLQueryItem(name: "format", value: format)]
            if let limit, !limit.isEmpty {
                items.append(URLQueryItem(name: "limit", value: limit))
            }
            if let chunkSize, !chunkSize.isEmpty {
                items.append(URLQueryItem(name: "chunkSize", value: chunkSize))
            }
            return try BrowserToolRequest(method: "GET", path: "/readPage", queryItems: items)
        case "navigate":
            guard let url = BrowserToolCommandParser.navigateTarget(from: &args) else {
                throw BrowserToolArgumentError.invalid("navigate requires a URL or search phrase")
            }
            return try BrowserToolRequest(method: "POST", path: "/navigate", object: ["url": url])
        case "open":
            guard let analysisID = args.value(after: "--analysis") ?? args.value(after: "--analysis-id"),
                  let controlID = args.value(after: "--control") ?? args.value(after: "--control-id") else {
                throw BrowserToolArgumentError.invalid("open requires --analysis and --control")
            }
            return try BrowserToolRequest(method: "POST", path: "/open", object: [
                "analysisID": analysisID,
                "controlID": controlID,
                "allowDangerous": false
            ])
        case "double-click", "doubleclick", "double_click":
            let analysisID = args.value(after: "--analysis") ?? args.value(after: "--analysis-id")
            let controlID = args.value(after: "--control") ?? args.value(after: "--control-id")
            let selector = args.value(after: "--selector")
            let label = args.value(after: "--label") ?? args.value(after: "--name")
            let role = args.value(after: "--role")
            let text = args.value(after: "--text")
            let placeholder = args.value(after: "--placeholder")
            let testID = args.value(after: "--testid") ?? args.value(after: "--test-id")
            let x = args.value(after: "--x").flatMap(Double.init)
            let y = args.value(after: "--y").flatMap(Double.init)
            guard (analysisID != nil && controlID != nil) || selector != nil || label != nil || role != nil || placeholder != nil || testID != nil || (x != nil && y != nil) else {
                throw BrowserToolArgumentError.invalid("double-click requires --analysis/--control, --selector, --label, --role, --placeholder, --testid, or --x/--y")
            }
            var object: [String: Any] = ["allowDangerous": false]
            if let analysisID { object["analysisID"] = analysisID }
            if let controlID { object["controlID"] = controlID }
            if let selector { object["selector"] = selector }
            if let label { object["label"] = label }
            if let role { object["role"] = role }
            if let text { object["text"] = text }
            if let placeholder { object["placeholder"] = placeholder }
            if let testID { object["testID"] = testID }
            if let x { object["x"] = x }
            if let y { object["y"] = y }
            return try BrowserToolRequest(method: "POST", path: "/doubleClick", object: object)
        case "click":
            let analysisID = args.value(after: "--analysis") ?? args.value(after: "--analysis-id")
            let controlID = args.value(after: "--control") ?? args.value(after: "--control-id")
            let selector = args.value(after: "--selector")
            let label = args.value(after: "--label") ?? args.value(after: "--name")
            let role = args.value(after: "--role")
            let text = args.value(after: "--text")
            let placeholder = args.value(after: "--placeholder")
            let testID = args.value(after: "--testid") ?? args.value(after: "--test-id")
            let x = args.value(after: "--x").flatMap(Double.init)
            let y = args.value(after: "--y").flatMap(Double.init)
            var object: [String: Any] = ["allowDangerous": false]
            if let analysisID { object["analysisID"] = analysisID }
            if let controlID { object["controlID"] = controlID }
            if let selector { object["selector"] = selector }
            if let label { object["label"] = label }
            if let role { object["role"] = role }
            if let text { object["text"] = text }
            if let placeholder { object["placeholder"] = placeholder }
            if let testID { object["testID"] = testID }
            if let x { object["x"] = x }
            if let y { object["y"] = y }
            return try BrowserToolRequest(method: "POST", path: "/click", object: object)
        case "type", "fill":
            let analysisID = args.value(after: "--analysis") ?? args.value(after: "--analysis-id")
            let controlID = args.value(after: "--control") ?? args.value(after: "--control-id")
            let selector = args.value(after: "--selector")
            let label = args.value(after: "--label") ?? args.value(after: "--name")
            let role = args.value(after: "--role")
            let placeholder = args.value(after: "--placeholder")
            let testID = args.value(after: "--testid") ?? args.value(after: "--test-id")
            guard let text = args.value(after: "--text") ?? args.remainingText() else {
                throw BrowserToolArgumentError.invalid("\(command) requires --text")
            }
            guard (analysisID != nil && controlID != nil) || selector != nil || label != nil || role != nil || placeholder != nil || testID != nil else {
                throw BrowserToolArgumentError.invalid("\(command) requires --analysis/--control, --selector, --label, --role, --placeholder, or --testid")
            }
            var object: [String: Any] = [
                "text": text,
                "clear": !args.contains("--append"),
                "allowDangerous": false
            ]
            if let analysisID { object["analysisID"] = analysisID }
            if let controlID { object["controlID"] = controlID }
            if let selector { object["selector"] = selector }
            if let label { object["label"] = label }
            if let role { object["role"] = role }
            if let placeholder { object["placeholder"] = placeholder }
            if let testID { object["testID"] = testID }
            return try BrowserToolRequest(method: "POST", path: command.lowercased() == "fill" ? "/fill" : "/type", object: object)
        case "set-value", "setvalue":
            let analysisID = args.value(after: "--analysis") ?? args.value(after: "--analysis-id")
            let controlID = args.value(after: "--control") ?? args.value(after: "--control-id")
            let selector = args.value(after: "--selector")
            let label = args.value(after: "--label") ?? args.value(after: "--name")
            let role = args.value(after: "--role")
            let placeholder = args.value(after: "--placeholder")
            let testID = args.value(after: "--testid") ?? args.value(after: "--test-id")
            guard let text = args.value(after: "--text") ?? args.remainingText() else {
                throw BrowserToolArgumentError.invalid("set-value requires --text")
            }
            guard (analysisID != nil && controlID != nil) || selector != nil || label != nil || role != nil || placeholder != nil || testID != nil else {
                throw BrowserToolArgumentError.invalid("set-value requires --analysis/--control, --selector, --label, --role, --placeholder, or --testid")
            }
            var object: [String: Any] = [
                "text": text,
                "allowDangerous": false
            ]
            if let analysisID { object["analysisID"] = analysisID }
            if let controlID { object["controlID"] = controlID }
            if let selector { object["selector"] = selector }
            if let label { object["label"] = label }
            if let role { object["role"] = role }
            if let placeholder { object["placeholder"] = placeholder }
            if let testID { object["testID"] = testID }
            return try BrowserToolRequest(method: "POST", path: "/setValue", object: object)
        case "replace-text", "replacetext":
            let analysisID = args.value(after: "--analysis") ?? args.value(after: "--analysis-id")
            let controlID = args.value(after: "--control") ?? args.value(after: "--control-id")
            guard let find = args.value(after: "--find") ?? args.value(after: "--old"),
                  let replacement = args.value(after: "--with") ?? args.value(after: "--replacement") ?? args.value(after: "--text") else {
                throw BrowserToolArgumentError.invalid("replace-text requires --find and --with")
            }
            var object: [String: Any] = [
                "find": find,
                "replacement": replacement,
                "all": !args.contains("--first"),
                "allowDangerous": false
            ]
            if let analysisID { object["analysisID"] = analysisID }
            if let controlID { object["controlID"] = controlID }
            if let selector = args.value(after: "--selector") {
                object["selector"] = selector
            }
            return try BrowserToolRequest(method: "POST", path: "/replaceText", object: object)
        case "find-control", "findcontrol", "locator":
            let query = findControlQuery(from: &args)
            guard let query else {
                throw BrowserToolArgumentError.invalid("\(command) requires --query or locator text")
            }
            var items = [URLQueryItem(name: "query", value: query)]
            if let role = args.value(after: "--role") {
                items.append(URLQueryItem(name: "role", value: role))
            }
            if let limit = args.value(after: "--limit") {
                items.append(URLQueryItem(name: "limit", value: limit))
            }
            return try BrowserToolRequest(method: "GET", path: command.lowercased() == "locator" ? "/locator" : "/findControl", queryItems: items)
        case "click-control", "clickcontrol":
            let analysisID = args.value(after: "--analysis") ?? args.value(after: "--analysis-id")
            let controlID = args.value(after: "--control") ?? args.value(after: "--control-id")
            let label = args.value(after: "--label") ?? args.value(after: "--query") ?? args.remainingText()
            guard label != nil || (analysisID != nil && controlID != nil) else {
                throw BrowserToolArgumentError.invalid("click-control requires --label or --analysis/--control")
            }
            var object: [String: Any] = [
                "allowDangerous": false
            ]
            if let label { object["label"] = label }
            if let analysisID { object["analysisID"] = analysisID }
            if let controlID { object["controlID"] = controlID }
            if let role = args.value(after: "--role") {
                object["role"] = role
            }
            return try BrowserToolRequest(method: "POST", path: "/clickControl", object: object)
        case "verify-text", "verifytext":
            guard let text = args.value(after: "--text") ?? args.remainingText() else {
                throw BrowserToolArgumentError.invalid("verify-text requires text")
            }
            return try BrowserToolRequest(method: "POST", path: "/verifyText", object: [
                "text": text,
                "absent": args.contains("--absent")
            ])
        case "wait-saved", "waitsaved":
            var object: [String: Any] = [:]
            if let timeout = args.value(after: "--timeout").flatMap(Double.init) {
                object["timeoutSeconds"] = timeout
            }
            return try BrowserToolRequest(method: "POST", path: "/waitSaved", object: object)
        case "google-find-replace", "googlefindreplace":
            guard let find = args.value(after: "--find") ?? args.value(after: "--old"),
                  let replacement = args.value(after: "--with") ?? args.value(after: "--replacement") ?? args.value(after: "--text") else {
                throw BrowserToolArgumentError.invalid("google-find-replace requires --find and --with")
            }
            return try BrowserToolRequest(method: "POST", path: "/googleFindReplace", object: [
                "find": find,
                "replacement": replacement,
                "all": !args.contains("--first")
            ])
        case "google-docs-find", "googledocsfind":
            guard let query = args.value(after: "--query") ?? args.value(after: "--text") ?? args.remainingText() else {
                throw BrowserToolArgumentError.invalid("google-docs-find requires --query")
            }
            return try BrowserToolRequest(method: "POST", path: "/googleDocsFind", object: [
                "query": query,
                "closeFindBar": !args.contains("--keep-open")
            ])
        case "google-docs-insert", "googledocsinsert":
            let verify = args.value(after: "--verify")
            guard let text = args.value(after: "--text") ?? args.value(after: "--body") ?? args.remainingText() else {
                throw BrowserToolArgumentError.invalid("google-docs-insert requires --text")
            }
            var object: [String: Any] = [
                "text": text,
                "waitSaved": !args.contains("--no-wait-saved")
            ]
            if let verify {
                object["verifyText"] = verify
            }
            return try BrowserToolRequest(method: "POST", path: "/googleDocsInsert", object: object)
        case "google-docs-read-document", "googledocsreaddocument", "google-docs-read", "googledocsread":
            return try BrowserToolRequest(method: "POST", path: "/googleDocsReadDocument", object: [:])
        case "google-docs-read-visible-page", "googledocsreadvisiblepage", "google-docs-read-visible", "googledocsreadvisible", "google-docs-read-page", "googledocsreadpage":
            var object: [String: Any] = [
                "format": args.value(after: "--format") ?? "markdown"
            ]
            if let limit = args.value(after: "--limit") {
                guard let parsedLimit = Int(limit) else {
                    throw BrowserToolArgumentError.invalid("--limit must be an integer")
                }
                object["limit"] = parsedLimit
            }
            if let chunkSize = args.value(after: "--chunk-size") ?? args.value(after: "--chunk") {
                guard let parsedChunkSize = Int(chunkSize) else {
                    throw BrowserToolArgumentError.invalid("--chunk-size must be an integer")
                }
                object["chunkSize"] = parsedChunkSize
            }
            return try BrowserToolRequest(method: "POST", path: "/googleDocsReadVisiblePage", object: object)
        case "google-docs-replace-document", "googledocsreplacedocument":
            let verify = args.value(after: "--verify")
            guard let text = args.value(after: "--text") ?? args.value(after: "--body") ?? args.remainingText() else {
                throw BrowserToolArgumentError.invalid("google-docs-replace-document requires --text")
            }
            var object: [String: Any] = ["text": text]
            if let verify {
                object["verifyText"] = verify
            }
            return try BrowserToolRequest(method: "POST", path: "/googleDocsReplaceDocument", object: object)
        case "google-drive-open", "googledriveopen", "drive-open":
            guard let name = args.value(after: "--name")
                ?? args.value(after: "--title")
                ?? args.value(after: "--text")
                ?? args.remainingText() else {
                throw BrowserToolArgumentError.invalid("google-drive-open requires --name")
            }
            var object: [String: Any] = ["name": name]
            if let timeout = args.value(after: "--timeout").flatMap(Double.init) {
                object["timeoutSeconds"] = timeout
            }
            return try BrowserToolRequest(method: "POST", path: "/googleDriveOpen", object: object)
        case "act":
            var object: [String: Any] = [:]
            if let analysisID = args.value(after: "--analysis") ?? args.value(after: "--analysis-id") {
                object["analysisID"] = analysisID
            }
            if let controlID = args.value(after: "--control") ?? args.value(after: "--control-id") {
                object["controlID"] = controlID
            }
            if let analysisID = args.value(after: "--set-analysis") ?? args.value(after: "--set-analysis-id") {
                object["setAnalysisID"] = analysisID
            }
            if let controlID = args.value(after: "--set-control") ?? args.value(after: "--set-control-id") {
                object["setControlID"] = controlID
            }
            if let analysisID = args.value(after: "--click-analysis") ?? args.value(after: "--click-analysis-id") {
                object["clickAnalysisID"] = analysisID
            }
            if let controlID = args.value(after: "--click-control") ?? args.value(after: "--click-control-id") {
                object["clickControlID"] = controlID
            }
            if let find = args.value(after: "--find") {
                object["find"] = find
            }
            if let set = args.value(after: "--set") ?? args.value(after: "--text") {
                object["set"] = set
            }
            if let role = args.value(after: "--role") {
                object["role"] = role
            }
            if let click = args.value(after: "--click") {
                object["click"] = click
            }
            if let clickRole = args.value(after: "--click-role") {
                object["clickRole"] = clickRole
            }
            if args.contains("--wait-saved") {
                object["waitSaved"] = true
            }
            if let verify = args.value(after: "--verify") {
                object["verify"] = verify
            }
            if let absent = args.value(after: "--absent") {
                object["absent"] = absent
            }
            if let timeout = args.value(after: "--timeout").flatMap(Double.init) {
                object["timeoutSeconds"] = timeout
            }
            guard !object.isEmpty else {
                throw BrowserToolArgumentError.invalid("act requires at least one of --find/--set, --click, --wait-saved, --verify, or --absent")
            }
            return try BrowserToolRequest(method: "POST", path: "/act", object: object)
        case "keypress":
            let modifiers = args.values(after: "--mod") + args.values(after: "--modifier")
            let key: String?
            if args.has("--key") {
                key = args.value(after: "--key")
            } else {
                key = args.nextValue()
            }
            guard let key else {
                throw BrowserToolArgumentError.invalid("keypress requires --key")
            }
            return try BrowserToolRequest(method: "POST", path: "/keypress", object: [
                "key": key,
                "modifiers": modifiers
            ])
        case "text", "insert-text":
            guard let text = args.value(after: "--text") ?? args.remainingText() else {
                throw BrowserToolArgumentError.invalid("text requires text content")
            }
            return try BrowserToolRequest(method: "POST", path: "/text", object: ["text": text])
        case "wait-text":
            let timeout = args.value(after: "--timeout").flatMap(Double.init) ?? 5
            guard let text = args.value(after: "--text") ?? args.remainingText() else {
                throw BrowserToolArgumentError.invalid("wait-text requires text content")
            }
            return try BrowserToolRequest(method: "POST", path: "/waitForText", object: [
                "text": text,
                "timeoutSeconds": timeout
            ])
        case "wait-selector":
            let timeout = args.value(after: "--timeout").flatMap(Double.init) ?? 5
            guard let selector = args.value(after: "--selector") ?? args.nextValue() else {
                throw BrowserToolArgumentError.invalid("wait-selector requires a selector")
            }
            return try BrowserToolRequest(method: "POST", path: "/waitForSelector", object: [
                "selector": selector,
                "timeoutSeconds": timeout
            ])
        case "batch":
            let json = args.value(after: "--json")
                ?? args.value(after: "--file").flatMap(readFile)
                ?? args.remainingText()
            guard let json, !json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw BrowserToolArgumentError.invalid("batch requires --json, --file, or a JSON argument")
            }
            return try BrowserToolRequest(method: "POST", path: "/batch", rawJSON: json)
        default:
            throw BrowserToolArgumentError.invalid("unknown command: \(command)")
        }
    }

    private static func findControlQuery(from args: inout BrowserToolArgumentCursor) -> String? {
        if let query = args.value(after: "--query") { return query }
        if let label = args.value(after: "--label") { return label }
        if let name = args.value(after: "--name") { return name }
        if let text = args.value(after: "--text") { return text }
        if let placeholder = args.value(after: "--placeholder") { return placeholder }
        if let testID = args.value(after: "--testid") { return testID }
        if let testID = args.value(after: "--test-id") { return testID }
        return args.remainingText()
    }
}
