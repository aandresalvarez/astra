import Foundation

/// One MCP server at an address ("streamable HTTP"): each message is a POST,
/// and the answer is JSON or a stream of events with the JSON in it.
final class MCPServerWeb: NSObject, MCPServerLink, URLSessionTaskDelegate, @unchecked Sendable {
    private static let byteLimit = 4_000_000

    private let address: URL
    private let session: URLSession
    private let lock = NSLock()
    /// What the server gave, to be sent with every further message.
    private var sessionID: String?
    private var version: String?
    /// Where the address leads, when that is another place.
    private var otherPlace: String?

    init(address: URL, configuration: URLSessionConfiguration, timeLimit: TimeInterval) {
        self.address = address
        configuration.timeoutIntervalForRequest = timeLimit
        configuration.timeoutIntervalForResource = timeLimit
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
        super.init()
    }

    func ask(_ request: Data, id: Int) async throws -> Data {
        let (bytes, response) = try await send(request)
        defer { bytes.task.cancel() }
        remember(response)
        guard (200..<300).contains(response.statusCode) else {
            throw await problem(response, bytes)
        }
        let type = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if type.contains("text/event-stream") { return try await event(in: bytes, answering: id) }
        let body = try await Self.reading { try await Self.all(of: bytes) }
        guard MCPServerMessage.isAnswer(body, to: id) else { throw MCPServerProblem.notAServer }
        return body
    }

    func tell(_ notification: Data) async throws {
        let (bytes, response) = try await send(notification)
        bytes.task.cancel()
        remember(response)
        if [401, 403].contains(response.statusCode) { throw MCPServerProblem.needsSignIn }
    }

    func agree(on version: String) async {
        // It becomes a header, so it has to look like a version.
        guard version.count <= 40, version.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-.".contains($0)) })
        else { return }
        lock.withLock { self.version = version }
    }

    /// Tells the server that this conversation is over. Also after a cancel,
    /// and it does not matter what the server says to it.
    func stop() async {
        let ending = lock.withLock { sessionID } == nil ? nil : request("DELETE")
        await Task.detached { [session] in
            if var ending {
                ending.timeoutInterval = 3
                _ = try? await session.data(for: ending, delegate: self)
            }
            session.invalidateAndCancel()
        }.value
    }

    // MARK: - Sending

    private func request(_ method: String) -> URLRequest {
        var request = URLRequest(url: address)
        request.httpMethod = method
        let (sessionID, version) = lock.withLock { (self.sessionID, self.version) }
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        return request
    }

    private func send(_ message: Data) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        var post = request("POST")
        post.httpBody = message
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        return try await Self.reading { [post] in
            let (bytes, response) = try await session.bytes(for: post, delegate: self)
            guard let response = response as? HTTPURLResponse else { throw MCPServerProblem.notAServer }
            return (bytes, response)
        }
    }

    private func remember(_ response: HTTPURLResponse) {
        guard let id = response.value(forHTTPHeaderField: "Mcp-Session-Id"), !id.isEmpty, id.count <= 1_024 else { return }
        lock.withLock { sessionID = id }
    }

    /// The message of a person's question must arrive where the person said. A
    /// move inside the same host is fine, when it takes the question with it.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let isSamePlace = request.url?.host?.lowercased() == address.host?.lowercased()
            && request.url?.scheme?.lowercased() == address.scheme?.lowercased()
            && request.url?.port == address.port
        guard isSamePlace, request.httpMethod == task.originalRequest?.httpMethod else {
            lock.withLock { otherPlace = request.url?.absoluteString }
            return completionHandler(nil)
        }
        completionHandler(request)
    }

    // MARK: - Reading

    private func event(in bytes: URLSession.AsyncBytes, answering id: Int) async throws -> Data {
        try await Self.reading {
            var line = Data()
            var event = Data()
            var count = 0
            for try await byte in bytes {
                count += 1
                guard count <= Self.byteLimit else { throw MCPServerProblem.tooMuch }
                guard byte == 0x0A else {
                    if byte != 0x0D { line.append(byte) }
                    continue
                }
                if line.isEmpty {
                    if MCPServerMessage.isAnswer(event, to: id) { return event }
                    event.removeAll()
                } else if line.starts(with: Data("data:".utf8)) {
                    if !event.isEmpty { event.append(0x0A) }
                    event.append(line.dropFirst(5))
                }
                line.removeAll()
            }
            // The last event may end without its empty line.
            if line.starts(with: Data("data:".utf8)) { event.append(line.dropFirst(5)) }
            guard MCPServerMessage.isAnswer(event, to: id) else { throw MCPServerProblem.notAServer }
            return event
        }
    }

    private static func all(of bytes: URLSession.AsyncBytes) async throws -> Data {
        var body = Data()
        for try await byte in bytes {
            guard body.count < byteLimit else { throw MCPServerProblem.tooMuch }
            body.append(byte)
        }
        return body
    }

    private func problem(_ response: HTTPURLResponse, _ bytes: URLSession.AsyncBytes) async -> Error {
        switch response.statusCode {
        case 401, 403: return MCPServerProblem.needsSignIn
        case 300..<400:
            let place = lock.withLock { otherPlace }
            return MCPServerText.oneLine(place, limit: MCPServerText.lineLimit).map(MCPServerProblem.movedTo)
                ?? MCPServerProblem.status(response.statusCode)
        case 404, 405:
            return address.path.hasSuffix("/sse") ? MCPServerProblem.olderConnection : MCPServerProblem.notAServer
        default:
            // Some say in the protocol itself what is wrong.
            if let body = try? await Self.all(of: bytes) {
                do { _ = try MCPServerMessage.result(of: body) } catch MCPServerProblem.says(let line) {
                    return MCPServerProblem.says(line)
                } catch {}
            }
            return MCPServerProblem.status(response.statusCode)
        }
    }

    /// The errors of the network in the words of a check.
    private static func reading<Value>(_ work: () async throws -> Value) async throws -> Value {
        do {
            return try await work()
        } catch let error as URLError {
            try Task.checkCancellation()
            throw problem(error)
        }
    }

    private static func problem(_ error: URLError) -> MCPServerProblem {
        let host = MCPServerText.oneLine(error.failingURL?.host, limit: MCPServerText.nameLimit) ?? "The server"
        switch error.code {
        case .timedOut: return .noAnswer(nil)
        case .notConnectedToInternet, .dataNotAllowed: return .offline
        case .cannotFindHost, .dnsLookupFailed: return .hostNotFound(host)
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRequired,
             .appTransportSecurityRequiresSecureConnection:
            return .hostNotTrusted(host)
        case .badServerResponse, .cannotParseResponse: return .notAServer
        default: return .hostSilent(host)
        }
    }
}
