import Foundation
import ASTRACore

/// What a server said about itself.
struct MCPServerFinding: Equatable, Sendable {
    /// What the person typed.
    let input: String
    /// How ASTRA starts it or reaches it in a task.
    let server: PluginMCPServer
    let name: String?
    /// One line about it, when it gives one.
    let line: String?
    /// The titles of its tools, or their names.
    let tools: [String]
    /// It asked for a key or a sign-in, so nobody has seen its tools yet.
    var needsSignIn = false
}

enum MCPServerCheckResult: Equatable, Sendable {
    case works(MCPServerFinding)
    /// It asks for a key or a sign-in first. With what a program said before it
    /// gave up: nobody else can tell whether it was about the key.
    case needsSignIn(PluginMCPServer, lastWords: String?)
    /// Why it did not work, for the person.
    case failed(String)
}

/// Starts a server, or calls it, once, and asks what it can do. Only after a
/// click of the person: a command runs a program on this Mac.
struct MCPServerCheck: Sendable {
    /// The first start of `npx` or `uvx` also gets the program from the network.
    var timeToStart: TimeInterval = 60
    var timeToCall: TimeInterval = 30
    var goodbye = MCPServerProcess.Goodbye()
    /// What this Mac starts programs with. Not on the caller's thread: the first
    /// time it asks the person's shell.
    var environment: @Sendable () -> [String: String] = { RuntimeProcessEnvironment.enriched() }
    var webConfiguration: @Sendable () -> URLSessionConfiguration = { .ephemeral }

    func run(_ input: String) async -> MCPServerCheckResult {
        let server: PluginMCPServer
        do {
            server = try MCPServerReading.server(from: input)
        } catch {
            return .failed(Self.sentence(error))
        }
        do {
            let answers = try await answers(of: server)
            guard !answers.tools.isEmpty else { throw MCPServerProblem.noTools }
            return .works(MCPServerFinding(
                input: input, server: server, name: answers.name, line: answers.line, tools: answers.tools
            ))
        } catch {
            return Self.needsKey(error, server) ?? .failed(Self.sentence(error))
        }
    }

    // MARK: - Asking

    private func answers(of server: PluginMCPServer) async throws -> MCPServerAnswers {
        switch server.transport {
        case .stdio:
            let process = try await MCPServerProcess.start(launch(of: server), goodbye: goodbye)
            do {
                return try await asking(process, within: timeToStart) { await process.stop() }
            } catch MCPServerProblem.noAnswer {
                throw await process.silence()
            }
        case .http:
            guard let address = server.url else { throw MCPServerProblem.notReadable }
            let web = MCPServerWeb(address: address, configuration: webConfiguration(), timeLimit: timeToCall)
            return try await asking(web, within: timeToCall) { await web.stop() }
        case .sse: throw MCPServerProblem.olderConnection
        }
    }

    /// It always ends the server, also when the person went away meanwhile.
    private func asking(
        _ link: some MCPServerLink, within limit: TimeInterval, stop: () async -> Void
    ) async throws -> MCPServerAnswers {
        let result: Result<MCPServerAnswers, Error>
        do {
            result = .success(try await withThrowingTaskGroup(of: MCPServerAnswers?.self) { group in
                group.addTask { try await MCPServerInterview.run(on: link) }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                    return nil
                }
                defer { group.cancelAll() }
                guard let first = try await group.next(), let answers = first else { throw MCPServerProblem.noAnswer(nil) }
                return answers
            })
        } catch {
            result = .failure(error)
        }
        await stop()
        return try result.get()
    }

    // MARK: - Starting

    private func launch(of server: PluginMCPServer) async throws -> MCPServerProcess.Launch {
        let command = server.command ?? ""
        let environment = await Self.away(environment)
        guard let path = CapabilityProgramFinder.path(of: command, environment: environment) else {
            throw MCPServerProblem.programMissing((command as NSString).lastPathComponent)
        }
        return MCPServerProcess.Launch(
            path: path, arguments: server.arguments, environment: MCPServerEnvironment.forServer(environment)
        )
    }

    /// Work that waits for files or for a program, on a thread that may wait.
    static func away<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: work()) }
        }
    }

    // MARK: - Words

    /// The check never has the keys that the JSON names: ASTRA does not read
    /// them. So a program that names some and does not work without them can be
    /// a good one, whatever it says. Nil when a key explains nothing.
    private static func needsKey(_ error: Error, _ server: PluginMCPServer) -> MCPServerCheckResult? {
        let namesKeys = server.transport == .stdio && !server.environmentKeys.isEmpty
        switch error as? MCPServerProblem {
        case .needsSignIn: return .needsSignIn(server, lastWords: nil)
        case .ended(let line), .noAnswer(let line): return namesKeys ? .needsSignIn(server, lastWords: line) : nil
        case .says(let line): return namesKeys ? .needsSignIn(server, lastWords: line) : nil
        default: return nil
        }
    }

    private static func sentence(_ error: Error) -> String {
        if error is CancellationError { return "The check was stopped." }
        return (error as? MCPServerProblem ?? .notReadable).sentence
    }
}

/// Reads what somebody pasted as one server that ASTRA may start or call. It
/// asks the same rules as the review of a pasted server, before anything runs.
enum MCPServerReading {
    static func server(from input: String) throws -> PluginMCPServer {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("http"), MCPServerKeys.isIn(address: text) { throw MCPServerProblem.keyInAddress }
        guard let intent = MCPInstallIntentParser.parse(text) else { throw unreadable(text) }
        try refuseKeys(in: intent, text)
        guard intent.serverSpecs.count <= 1 else { throw MCPServerProblem.severalServers(intent.serverSpecs.count) }
        // The parser of a command knows no quotation marks: it would cut an
        // argument in two.
        if intent.kind == .stdioCommand, text.contains(where: { "\"'“”".contains($0) }) {
            throw MCPServerProblem.quotationMarks
        }
        try allow(intent)

        var state = CapabilityMCPInstallReviewDraftFactory.draftState(from: intent)
        state.draft.serverID = serverID(state.draft.serverID)
        guard var server = try? state.draft.makeServer(declaredEnvironmentKeys: state.declaredEnvironmentKeys) else {
            throw MCPServerProblem.notReadable
        }
        // No shell stands between ASTRA and the program, so nobody else would
        // read "~", neither now nor in a task.
        server.command = server.command.map(withHome)
        server.arguments = server.arguments.map(withHome)
        if let command = server.command, command.contains("/"), !command.hasPrefix("/") {
            throw MCPServerProblem.wholePath(command)
        }
        return server
    }

    /// Before anything runs, and before any other complaint: the person should
    /// not repair a text that ASTRA then refuses.
    private static func refuseKeys(in intent: MCPInstallIntent, _ text: String) throws {
        for spec in intent.serverSpecs {
            if MCPServerKeys.isIn(arguments: [spec.command ?? ""] + spec.arguments) { throw MCPServerProblem.keyInCommand }
            if let url = spec.url, MCPServerKeys.isIn(address: url.absoluteString) { throw MCPServerProblem.keyInAddress }
        }
        if MCPServerKeys.hasHeaders(json: text) { throw MCPServerProblem.headers }
    }

    private static func allow(_ intent: MCPInstallIntent) throws {
        let policy = MCPInstallPolicy.decision(for: intent)
        guard !policy.canReview else { return }
        for spec in intent.serverSpecs {
            if spec.transport != .stdio, let scheme = spec.url?.scheme?.lowercased(), scheme != "https" {
                throw MCPServerProblem.notSecure
            }
            if spec.transport == .stdio, let command = spec.command, let reason = LocalToolSecurityPolicy
                .unsafeInvocationReason(command: command, arguments: spec.arguments.joined(separator: " ")) {
                throw MCPServerProblem.notSafe(reason)
            }
        }
        throw MCPServerProblem.blocked(policy.blockers.first ?? policy.summary)
    }

    private static func unreadable(_ text: String) -> MCPServerProblem {
        let isCommand = !text.hasPrefix("{") && !text.hasPrefix("[") && !text.lowercased().hasPrefix("http")
        return isCommand && text.contains { ";|&`$<>".contains($0) } ? .shellSigns : .notReadable
    }

    /// Permissions are written as `mcp__<server>__<tool>`, so the ID keeps to
    /// plain letters and has no double line.
    private static func serverID(_ id: String) -> String {
        CapabilityFormID.isUsable(id) && !id.contains("__") ? id : CapabilityFormID.slug(id)
    }

    private static func withHome(_ word: String) -> String {
        word == "~" || word.hasPrefix("~/") ? (word as NSString).expandingTildeInPath : word
    }
}

/// What a server under check gets from the environment of ASTRA: how to find
/// programs, the home folder, the language and the way to the network. Keys and
/// everything else that only ASTRA or its agents need stay here.
enum MCPServerEnvironment {
    private static let names: Set<String> = [
        "PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "TZ", "DOCKER_HOST", "DOCKER_CONTEXT",
        "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_EXTRA_CA_CERTS", "REQUESTS_CA_BUNDLE", "NVM_DIR", "VOLTA_HOME"
    ]
    private static let anyCaseNames: Set<String> = ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"]

    static func forServer(_ environment: [String: String]) -> [String: String] {
        environment.filter { name, _ in
            names.contains(name) || name.hasPrefix("LC_") || name.hasPrefix("XDG_")
                || anyCaseNames.contains(name.uppercased())
        }
    }
}
