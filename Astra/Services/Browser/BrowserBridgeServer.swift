import Foundation
import Network

struct BrowserBridgeRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let queryItems: [String: String]
    let body: Data

    func decodeJSON<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: body)
    }

    func queryValue(_ name: String) -> String? {
        queryItems[name]
    }

    func headerValue(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    /// The tokens the caller sent, in either header the bridge reads.
    var accessTokens: [String] {
        let prefix = "Bearer "
        let bearer = headerValue("authorization").flatMap { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil }
        return [headerValue("x-astra-browser-token"), bearer].compactMap { $0 }
    }
}

struct BrowserBridgeResponse {
    let statusCode: Int
    let contentType: String
    let body: Data

    static func json(_ object: Any, statusCode: Int = 200) -> BrowserBridgeResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]))
            ?? Data(#"{"ok":false,"error":"encoding_failed"}"#.utf8)
        return BrowserBridgeResponse(statusCode: statusCode, contentType: "application/json; charset=utf-8", body: data)
    }

    static func rawJSON(_ json: String, statusCode: Int = 200) -> BrowserBridgeResponse {
        BrowserBridgeResponse(statusCode: statusCode, contentType: "application/json; charset=utf-8", body: Data(json.utf8))
    }
}

final class BrowserBridgeRateLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private let maxRequests: Int
    private let window: TimeInterval
    private let now: () -> Date
    private var requestTimes: [Date] = []

    init(maxRequests: Int = 120, window: TimeInterval = 1, now: @escaping () -> Date = Date.init) {
        self.maxRequests = maxRequests
        self.window = window
        self.now = now
    }

    func allowsRequest() -> Bool {
        guard maxRequests > 0, window > 0 else { return false }

        lock.lock()
        defer { lock.unlock() }

        let current = now()
        let cutoff = current.addingTimeInterval(-window)
        requestTimes.removeAll { $0 <= cutoff }
        guard requestTimes.count < maxRequests else { return false }
        requestTimes.append(current)
        return true
    }
}

/// The token of a browser session's bridge. Stop replaces it, so the stopped
/// run is known by the token it still holds and the next run gets the new one.
final class BrowserBridgeAccess: @unchecked Sendable {
    private let lock = NSLock()
    private var current: String
    private var stopped: Set<String> = []

    init(token: String = BrowserBridgeServer.generateAccessToken()) { current = token }

    var token: String { lock.withLock { current } }

    func refuseCurrentToken() { refuse(token) }

    /// The token of a run that is over. A newer one stays: the next run can
    /// have it already.
    func refuse(_ token: String) {
        lock.withLock {
            stopped.insert(token)
            if token == current { current = BrowserBridgeServer.generateAccessToken() }
        }
    }

    /// A stopped token still gets in, to be told why it is refused.
    func admits(_ token: String) -> Bool { lock.withLock { token == current || stopped.contains(token) } }
    func isStopped(_ token: String) -> Bool { lock.withLock { stopped.contains(token) } }
}

final class BrowserBridgeServer: @unchecked Sendable {
    typealias RouteHandler = @Sendable (BrowserBridgeRequest) async -> BrowserBridgeResponse
    typealias EndpointHandler = @Sendable (String?) -> Void

    private enum RequestParseResult {
        case pending
        case invalid(String)
        case complete(BrowserBridgeRequest)
    }

    private let queue = DispatchQueue(label: "com.coral.astra.browser-bridge")
    private let route: RouteHandler
    private let onEndpointChanged: EndpointHandler
    private let access: BrowserBridgeAccess?
    private let rateLimiter: BrowserBridgeRateLimiter
    private let cancelsAbandonedRequests: Bool
    private var listener: NWListener?

    /// - Parameter cancelsAbandonedRequests: cancels a request whose caller hung
    ///   up. For a server whose requests can wait: the caller may have asked
    ///   again by then, and the old request must not act as well.
    init(
        requiredAccessToken: String? = nil,
        access: BrowserBridgeAccess? = nil,
        cancelsAbandonedRequests: Bool = false,
        rateLimiter: BrowserBridgeRateLimiter = BrowserBridgeRateLimiter(),
        route: @escaping RouteHandler,
        onEndpointChanged: @escaping EndpointHandler
    ) {
        let required = requiredAccessToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.access = access ?? (required.isEmpty ? nil : BrowserBridgeAccess(token: required))
        self.rateLimiter = rateLimiter
        self.cancelsAbandonedRequests = cancelsAbandonedRequests
        self.route = route
        self.onEndpointChanged = onEndpointChanged
    }

    static func generateAccessToken() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    /// Holds the server until the listener is closed: whoever stops it often
    /// lets go of it in the next line, and the port would stay open.
    func stop() {
        queue.async { [self] in
            listener?.cancel()
            listener = nil
            onEndpointChanged(nil)
        }
    }

    private func startOnQueue() {
        guard listener == nil else { return }

        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)

            let listener = try NWListener(using: parameters, on: .any)
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if let port = listener?.port {
                        self.onEndpointChanged("http://127.0.0.1:\(port.rawValue)")
                    }
                case .failed, .cancelled:
                    self.onEndpointChanged(nil)
                case .setup, .waiting:
                    break
                @unknown default:
                    break
                }
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            onEndpointChanged(nil)
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, accumulated: Data())
    }

    private func receive(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, _, error in
            guard let self else { return }
            guard error == nil else {
                connection.cancel()
                return
            }

            var buffer = accumulated
            if let data {
                buffer.append(data)
            }

            switch Self.parseRequest(from: buffer) {
            case .complete(let request):
                guard self.isAuthorized(request) else {
                    self.send(.json(["ok": false, "error": "unauthorized_browser_bridge_request"], statusCode: 403), on: connection)
                    return
                }
                guard self.rateLimiter.allowsRequest() else {
                    self.send(.json(["ok": false, "error": "browser_bridge_rate_limited"], statusCode: 429), on: connection)
                    return
                }
                let answer = Task {
                    let response = await self.route(request)
                    self.send(response, on: connection)
                }
                if self.cancelsAbandonedRequests { self.cancel(answer, whenCallerLeaves: connection) }
                return
            case .invalid(let reason):
                self.send(.json(["ok": false, "error": reason], statusCode: 400), on: connection)
                return
            case .pending:
                break
            }

            guard buffer.count < 1024 * 1024 else {
                self.send(.json(["ok": false, "error": "request_too_large"], statusCode: 413), on: connection)
                return
            }

            self.receive(on: connection, accumulated: buffer)
        }
    }

    private func cancel(_ answer: Task<Void, Never>, whenCallerLeaves connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
            guard error == nil, !isComplete else { return answer.cancel() }
            self?.cancel(answer, whenCallerLeaves: connection)
        }
    }

    private func send(_ response: BrowserBridgeResponse, on connection: NWConnection) {
        var header = ""
        header += "HTTP/1.1 \(response.statusCode) \(Self.reasonPhrase(for: response.statusCode))\r\n"
        header += "Content-Type: \(response.contentType)\r\n"
        header += "Content-Length: \(response.body.count)\r\n"
        header += "Connection: close\r\n\r\n"

        var payload = Data(header.utf8)
        payload.append(response.body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func isAuthorized(_ request: BrowserBridgeRequest) -> Bool {
        guard let access else { return true }
        return request.accessTokens.contains(where: access.admits)
    }

    private static func parseRequest(from data: Data) -> RequestParseResult {
        guard let separatorRange = data.range(of: Data("\r\n\r\n".utf8)) else { return .pending }
        let headerData = data[..<separatorRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else { return .invalid("invalid_request_headers") }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .invalid("invalid_request_line") }
        let requestParts = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard requestParts.count >= 2 else { return .invalid("invalid_request_line") }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            headers[key] = value
        }

        let contentLength: Int
        if let rawContentLength = headers["content-length"] {
            guard let parsed = Int(rawContentLength), parsed >= 0 else {
                return .invalid("invalid_content_length")
            }
            contentLength = parsed
        } else {
            contentLength = 0
        }
        guard contentLength <= 1024 * 1024 else {
            return .invalid("request_too_large")
        }
        let bodyStart = separatorRange.upperBound
        guard contentLength <= data.count - bodyStart else { return .pending }
        let bodyEnd = bodyStart + contentLength
        let body = data[bodyStart..<bodyEnd]
        let requestTarget = requestParts[1]
        let components = URLComponents(string: requestTarget)
        let path = components?.path.isEmpty == false ? components?.path ?? requestTarget : requestTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? requestTarget
        var queryItems: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            if let value = item.value {
                queryItems[item.name] = value
            }
        }

        return .complete(BrowserBridgeRequest(
            method: requestParts[0].uppercased(),
            path: path,
            headers: headers,
            queryItems: queryItems,
            body: Data(body)
        ))
    }

    private static func reasonPhrase(for statusCode: Int) -> String {
        switch statusCode {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        default: return "OK"
        }
    }
}
