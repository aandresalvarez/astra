import Darwin
import Foundation
import ASTRACore
import HostControlToolSupport

@main
struct AstraHostControlTool {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if let relay = AstraHostControlBrokerRelay(environment: ProcessInfo.processInfo.environment) {
            if arguments.isEmpty {
                AstraHostControlBrokerClient.run(relay: relay)
            } else {
                Darwin.exit(AstraHostControlBrokerCLI.run(arguments: arguments, relay: relay))
            }
            return
        }
        if !arguments.isEmpty {
            FileHandle.standardError.write(Data(
                "astra-host-control commands require an active ASTRA broker session.\n".utf8
            ))
            Darwin.exit(2)
        }
        AstraHostControlToolMain.run()
    }
}

/// Carries one request at a time to the broker, over whichever transport this
/// run can actually reach.
///
/// The socket is tried first and kept for the rest of the process once it
/// works: it is the transport with a peer identity, so preferring it is not a
/// performance choice. Only a failure to *establish* it falls through to the
/// file drop — a sandboxed provider gets EPERM from `connect(2)` before a byte
/// moves. A socket that connects and then breaks is a real failure and is
/// reported as one; retrying such a run on the drop would quietly downgrade the
/// identity check on a run that had no need to.
private final class AstraHostControlBrokerRelay {
    private enum Transport {
        case socket(String)
        case fileDrop(directory: String, token: String)
    }

    private let candidates: [Transport]
    private var bound: Transport?
    private var socketDescriptor: Int32 = -1
    private var pendingReply = Data()

    init?(environment: [String: String]) {
        func value(_ key: String) -> String? {
            guard let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return raw
        }

        var candidates: [Transport] = []
        if let socketPath = value(HostControlBrokerIPC.endpointEnvironmentKey) {
            candidates.append(.socket(socketPath))
        }
        if let directory = value(HostControlBrokerFileDrop.directoryEnvironmentKey),
           let token = value(HostControlBrokerFileDrop.tokenEnvironmentKey) {
            candidates.append(.fileDrop(directory: directory, token: token))
        }
        guard !candidates.isEmpty else { return nil }
        self.candidates = candidates
    }

    func request(_ line: String) throws -> String {
        if let bound {
            return try send(line, over: bound)
        }
        var lastError: Error = HostControlBrokerClientError.unavailable
        for candidate in candidates {
            do {
                let reply = try send(line, over: candidate)
                bound = candidate
                return reply
            } catch {
                lastError = error
                closeSocket()
            }
        }
        throw lastError
    }

    func close() {
        closeSocket()
    }

    private func send(_ line: String, over transport: Transport) throws -> String {
        switch transport {
        case .socket(let path):
            if socketDescriptor < 0 {
                socketDescriptor = try AstraHostControlBrokerClient.connect(socketPath: path)
            }
            return try AstraHostControlBrokerClient.exchange(
                line,
                descriptor: socketDescriptor,
                pending: &pendingReply
            )
        case .fileDrop(let directory, let token):
            return try HostControlBrokerFileDropClient.exchange(
                line,
                directory: directory,
                token: token
            )
        }
    }

    private func closeSocket() {
        guard socketDescriptor >= 0 else { return }
        Darwin.close(socketDescriptor)
        socketDescriptor = -1
        pendingReply = Data()
    }
}

private enum AstraHostControlBrokerClient {
    private static let maximumReplyBytes = 1_048_576

    static func run(relay: AstraHostControlBrokerRelay) {
        defer { relay.close() }
        while let line = Swift.readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            do {
                let reply = try relay.request(line)
                if !reply.isEmpty {
                    writeLine(reply)
                }
            } catch {
                writeLine(brokerFailureLine(for: line, message: error.localizedDescription))
                relayBrokerFailure(error.localizedDescription)
                return
            }
        }
    }

    static func exchange(
        _ line: String,
        descriptor: Int32,
        pending: inout Data
    ) throws -> String {
        try writeLine(line, to: descriptor)
        return try readLine(from: descriptor, pending: &pending)
    }

    static func connect(socketPath: String) throws -> Int32 {
        let path = try HostControlBrokerIPC.validatedSocketPath(socketPath)
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < capacity else {
            throw HostControlBrokerClientError.invalidEndpoint
        }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            destination.initializeMemory(as: UInt8.self, repeating: 0)
            pathBytes.withUnsafeBytes { source in
                destination.copyBytes(from: source)
            }
        }

        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw HostControlBrokerClientError.unavailable
        }
        var noSigPipe: Int32 = 1
        _ = setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )
        var timeout = timeval(tv_sec: 305, tv_usec: 0)
        _ = setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        )

        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(
                    descriptor,
                    $0,
                    socklen_t(MemoryLayout<sockaddr_un>.size)
                )
            }
        }
        guard connected == 0 else {
            Darwin.close(descriptor)
            throw HostControlBrokerClientError.unavailable
        }
        return descriptor
    }

    private static func writeLine(_ line: String, to descriptor: Int32) throws {
        let data = Data((line + "\n").utf8)
        try data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    buffer.count - offset
                )
                if written < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw HostControlBrokerClientError.disconnected
                }
                guard written > 0 else {
                    throw HostControlBrokerClientError.disconnected
                }
                offset += written
            }
        }
    }

    private static func readLine(
        from descriptor: Int32,
        pending: inout Data
    ) throws -> String {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            if let newlineIndex = pending.firstIndex(of: 0x0A) {
                var line = String(decoding: pending[..<newlineIndex], as: UTF8.self)
                pending.removeSubrange(...newlineIndex)
                if line.last == "\r" {
                    line.removeLast()
                }
                return line
            }
            guard pending.count <= maximumReplyBytes else {
                throw HostControlBrokerClientError.replyTooLarge
            }

            let count = chunk.withUnsafeMutableBytes { buffer in
                Darwin.read(descriptor, buffer.baseAddress, buffer.count)
            }
            if count == 0 {
                throw HostControlBrokerClientError.disconnected
            }
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    throw HostControlBrokerClientError.timedOut
                }
                throw HostControlBrokerClientError.disconnected
            }
            pending.append(contentsOf: chunk.prefix(count))
        }
    }

    private static func relayBrokerFailure(_ message: String) {
        while let line = Swift.readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            writeLine(brokerFailureLine(for: line, message: message))
        }
    }

    private static func brokerFailureLine(for requestLine: String, message: String) -> String {
        let requestID: Any = {
            guard let data = requestLine.data(using: .utf8),
                  let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return NSNull()
            }
            return request["id"] ?? NSNull()
        }()
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestID,
            "error": [
                "code": -32000,
                "message": message
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: response),
              let line = String(data: data, encoding: .utf8) else {
            return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32000,"message":"ASTRA host-control broker failed."}}"#
        }
        return line
    }

    private static func writeLine(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }
}

private enum AstraHostControlBrokerCLI {
    static func run(arguments: [String], relay: AstraHostControlBrokerRelay) -> Int32 {
        defer { relay.close() }
        do {
            let invocation = try invocation(arguments)
            let request: [String: Any] = [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": [
                    "name": invocation.tool,
                    "arguments": invocation.arguments
                ]
            ]
            let requestData = try JSONSerialization.data(
                withJSONObject: request,
                options: [.sortedKeys]
            )
            guard let requestLine = String(data: requestData, encoding: .utf8) else {
                throw HostControlBrokerCLIError.invalidArguments
            }
            let response = try relay.request(requestLine)
            FileHandle.standardOutput.write(Data((response + "\n").utf8))
            return responseIndicatesFailure(response) ? 1 : 0
        } catch {
            FileHandle.standardError.write(Data(
                "\(error.localizedDescription)\n\(usage)\n".utf8
            ))
            return 2
        }
    }

    private struct Invocation {
        let tool: String
        let arguments: [String: Any]
    }

    private static func invocation(_ arguments: [String]) throws -> Invocation {
        guard let rawTool = arguments.first else {
            throw HostControlBrokerCLIError.invalidArguments
        }
        let tool = rawTool.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let remaining = Array(arguments.dropFirst())
        switch tool {
        case "mail":
            guard let args = MailReadRequest.arguments(fromCLI: remaining) else { throw HostControlBrokerCLIError.invalidArguments }
            return Invocation(tool: tool, arguments: args)
        case "history":
            let values = try parsedOptions(remaining, allowed: ["--event-id", "--before-id", "--offset"])
            var args: [String: Any] = [:]
            copy("--event-id", to: "event_id", from: values, into: &args)
            copy("--before-id", to: "before_id", from: values, into: &args)
            if let raw = values["--offset"] {
                guard let offset = Int(raw) else { throw HostControlBrokerCLIError.invalidArguments }
                args["offset"] = offset
            }
            guard TaskHistoryReadRequest.parse(args) != nil else { throw HostControlBrokerCLIError.invalidArguments }
            return Invocation(tool: tool, arguments: args)
        case "jira":
            return Invocation(tool: tool, arguments: try jiraArguments(remaining))
        case "redcap":
            return Invocation(tool: tool, arguments: try redcapArguments(remaining))
        case "ssh":
            return Invocation(tool: tool, arguments: try sshArguments(remaining))
        case "github" where remaining.first == GitHubReviewHostControlOperations.postReviewOption:
            // A request for ASTRA to post a review file, not a gh command. Only
            // the file's name travels; the broker reads it from the task folder.
            switch GitHubReviewHostControlOperations.arguments(fromCLI: remaining) {
            case .success(let arguments):
                return Invocation(tool: tool, arguments: arguments)
            case .failure(let invalid):
                throw HostControlBrokerCLIError.invalidRequest(invalid.message)
            }
        case "github" where remaining.first == GitHubChangeHostControlOperations.operationOption:
            // A request for ASTRA to make one GitHub change, not a gh command.
            // The broker's own rule decides what a well-formed one is.
            guard let changeArguments = GitHubChangeHostControlOperations.arguments(fromCLI: remaining) else {
                throw HostControlBrokerCLIError.invalidArguments
            }
            return Invocation(tool: tool, arguments: changeArguments)
        case "github", "gcloud", "bq":
            let commandArguments = remaining.first == "--"
                ? Array(remaining.dropFirst())
                : remaining
            guard !commandArguments.isEmpty else {
                throw HostControlBrokerCLIError.invalidArguments
            }
            return Invocation(tool: tool, arguments: ["arguments": commandArguments])
        default:
            throw HostControlBrokerCLIError.unsupportedTool(tool)
        }
    }

    private static func jiraArguments(_ arguments: [String]) throws -> [String: Any] {
        let values = try parsedOptions(
            arguments,
            allowed: [
                "--operation", "--alias", "--issue-key", "--jql",
                "--max-results", "--start-at", "--next-page-token", "--timeout-seconds",
                "--arguments-file"
            ]
        )
        var output: [String: Any] = [:]
        let operation = (values["--operation"] ?? "status")
            .replacingOccurrences(of: "-", with: "_")
            .lowercased()
        // Both lists are read from the broker. This parser, the broker, and the
        // app's shell policy have to agree on which operations exist, and a
        // third hand-written copy is how they stop agreeing.
        let isProposal = JiraHostControlOperations.proposalOperations.contains(operation)
        guard isProposal || JiraHostControlOperations.readOperations.contains(operation) else {
            throw HostControlBrokerCLIError.invalidArguments
        }
        output["operation"] = operation
        copy("--alias", to: "alias", from: values, into: &output)
        if isProposal {
            // A proposal's fields travel in one JSON file, not as options. A
            // ticket body is prose with newlines, quotes and backticks, and
            // none of that survives shell quoting or the relay's tokenizer.
            // Everything else the operation takes is in the file, so no other
            // content option is accepted here — a second source for the same
            // field would leave the user reviewing whichever one won.
            guard let file = values["--arguments-file"],
                  JiraHostControlOperations.isValidArgumentsFileName(file),
                  Set(values.keys).isSubset(of: ["--operation", "--alias", "--arguments-file", "--timeout-seconds"]) else {
                throw HostControlBrokerCLIError.invalidArguments
            }
            output[JiraHostControlOperations.argumentsFileKey] = file
        } else if values["--arguments-file"] != nil {
            throw HostControlBrokerCLIError.invalidArguments
        }
        copy("--issue-key", to: "issue_key", from: values, into: &output)
        copy("--jql", to: "jql", from: values, into: &output)
        copy("--next-page-token", to: "next_page_token", from: values, into: &output)
        if let value = values["--max-results"], let parsed = Int(value), parsed > 0 {
            output["max_results"] = parsed
        } else if values["--max-results"] != nil {
            throw HostControlBrokerCLIError.invalidArguments
        }
        if let value = values["--start-at"], let parsed = Int(value), parsed >= 0 {
            output["start_at"] = parsed
        } else if values["--start-at"] != nil {
            throw HostControlBrokerCLIError.invalidArguments
        }
        if let value = values["--timeout-seconds"],
           let parsed = Double(value),
           parsed.isFinite,
           parsed > 0 {
            output["timeout_seconds"] = parsed
        } else if values["--timeout-seconds"] != nil {
            throw HostControlBrokerCLIError.invalidArguments
        }
        return output
    }

    /// Comma-separated on the command line, arrays over the wire. The split
    /// happens here so the broker only ever sees a typed list — a joined string
    /// forwarded verbatim would put separator handling inside the request
    /// builder, which is the part that must not be guessable from outside.
    private static func redcapArguments(_ arguments: [String]) throws -> [String: Any] {
        let values = try parsedOptions(
            arguments,
            allowed: [
                "--operation", "--alias", "--fields", "--forms", "--records",
                "--report-id", "--raw-or-label", "--timeout-seconds"
            ]
        )
        let operation = (values["--operation"] ?? "status").lowercased()
        guard REDCapHostControlPolicy.readOperations.contains(operation) else {
            throw HostControlBrokerCLIError.invalidArguments
        }
        var output: [String: Any] = ["operation": operation]
        copy("--alias", to: "alias", from: values, into: &output)
        copy("--report-id", to: "report_id", from: values, into: &output)
        copy("--raw-or-label", to: "raw_or_label", from: values, into: &output)
        for (option, key) in [("--fields", "fields"), ("--forms", "forms"), ("--records", "records")] {
            guard let list = values[option] else { continue }
            let entries = list
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !entries.isEmpty else { throw HostControlBrokerCLIError.invalidArguments }
            output[key] = entries
        }
        if let value = values["--timeout-seconds"],
           let parsed = Double(value),
           parsed.isFinite,
           parsed > 0 {
            output["timeout_seconds"] = parsed
        } else if values["--timeout-seconds"] != nil {
            throw HostControlBrokerCLIError.invalidArguments
        }
        return output
    }

    private static func sshArguments(_ arguments: [String]) throws -> [String: Any] {
        let values = try parsedOptions(
            arguments,
            allowed: ["--alias", "--timeout-seconds"]
        )
        guard let alias = values["--alias"], !alias.isEmpty else {
            throw HostControlBrokerCLIError.invalidArguments
        }
        var output: [String: Any] = ["alias": alias]
        if let value = values["--timeout-seconds"],
           let parsed = Double(value),
           parsed.isFinite,
           parsed > 0 {
            output["timeout_seconds"] = parsed
        } else if values["--timeout-seconds"] != nil {
            throw HostControlBrokerCLIError.invalidArguments
        }
        return output
    }

    private static func parsedOptions(
        _ arguments: [String],
        allowed: Set<String>
    ) throws -> [String: String] {
        guard arguments.count.isMultiple(of: 2) else {
            throw HostControlBrokerCLIError.invalidArguments
        }
        var values: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let key = arguments[index]
            let value = arguments[index + 1]
            guard allowed.contains(key),
                  values[key] == nil,
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw HostControlBrokerCLIError.invalidArguments
            }
            values[key] = value
            index += 2
        }
        return values
    }

    private static func copy(
        _ source: String,
        to destination: String,
        from values: [String: String],
        into output: inout [String: Any]
    ) {
        if let value = values[source] {
            output[destination] = value
        }
    }

    private static func responseIndicatesFailure(_ response: String) -> Bool {
        guard let data = response.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return true
        }
        if object["error"] != nil {
            return true
        }
        if let result = object["result"] as? [String: Any],
           result["isError"] as? Bool == true {
            return true
        }
        return false
    }

    private static let usage = """
    Usage:
      astra-host-control history [--before-id UUID | --event-id UUID [--offset N]]
      astra-host-control mail accounts|folders|search|get [--account ACCOUNT_ID] [--query TEXT] [--message-id ID] [--limit N]
      astra-host-control jira --operation status|search-jql|get-issue|get-comments|get-transitions [--alias NAME] [--jql JQL] [--issue-key KEY] [--max-results N] [--start-at N]
      astra-host-control jira --operation propose-issue|propose-comment|propose-update|propose-transition [--alias NAME] --arguments-file NAME.json
      astra-host-control redcap --operation status|project|metadata|user|record|report [--alias NAME] [--fields A,B] [--forms A,B] [--records 1,2] [--report-id N] [--raw-or-label raw|label]
      astra-host-control ssh --alias NAME
      astra-host-control github --post-review pr<NUMBER>_review.json
      astra-host-control github --operation post-comment --repository OWNER/REPO --number N --text-file NAME.md
      astra-host-control github --operation reply-to-thread --repository OWNER/REPO --number N --thread-id ID --text-file NAME.md
      astra-host-control github --operation resolve-thread --repository OWNER/REPO --number N --thread-id ID
      astra-host-control github --operation edit-pull-request --repository OWNER/REPO --number N [--title-file NAME.txt] [--text-file NAME.md]
      astra-host-control github|gcloud|bq -- ARGUMENT...

    redcap record and report write their rows to a file under the task
    directory and print only a receipt; nothing subject-level is returned on
    stdout.

    jira propose-* stage a change. Whether ASTRA sends it now or the user
    reviews it first depends on the task's permission level, and the reply
    says which. NAME.json is a JSON object in the task folder holding the
    operation's fields, the same ones the MCP tool takes (for example
    issue_key, comment and visibility for propose-comment). It is a file
    name, not a path.

    github --post-review asks ASTRA to post a review file you wrote in the
    task folder, as the permission level allows; the reply says whether it
    was posted.

    github --operation asks ASTRA to make one change the user asked for on
    a pull request or issue: a comment, a review-thread reply or
    resolution, or a pull request's title and description. The text is a
    .md or .txt file you wrote in the task folder, named, not a path. The
    reply says whether the change was made or is waiting for the user.
    """
}

private enum HostControlBrokerCLIError: LocalizedError {
    case invalidArguments
    case invalidRequest(String)
    case unsupportedTool(String)

    var errorDescription: String? {
        switch self {
        case .invalidArguments:
            "Invalid ASTRA host-control command arguments."
        case .invalidRequest(let message):
            "Invalid ASTRA host-control command arguments: \(message)"
        case .unsupportedTool(let tool):
            "Unsupported ASTRA host-control tool '\(tool)'."
        }
    }
}

private enum HostControlBrokerClientError: LocalizedError {
    case invalidEndpoint
    case unavailable
    case disconnected
    case timedOut
    case replyTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            "ASTRA host-control broker socket is invalid."
        case .unavailable:
            "ASTRA host-control broker is unavailable."
        case .disconnected:
            "ASTRA host-control broker disconnected."
        case .timedOut:
            "ASTRA host-control broker timed out."
        case .replyTooLarge:
            "ASTRA host-control broker reply exceeded its size limit."
        }
    }
}
