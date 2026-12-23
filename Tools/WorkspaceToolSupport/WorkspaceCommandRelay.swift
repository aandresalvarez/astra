import Foundation
import ASTRACore

/// How `astra-workspace` reaches the container from inside a provider.
///
/// A provider's own sandbox can refuse the Docker socket (Codex and
/// Antigravity do) and still let its commands write a file. So the command
/// hands its request to ASTRA through a folder ASTRA made for this run, and
/// ASTRA runs it with the same executor. Every relay run uses this one way in:
/// the provider needs no access to Docker, sandboxed or not.
public enum WorkspaceCommandRelay {
    public static let directoryKey = "ASTRA_WORKSPACE_RELAY_DROP"
    /// Not called a token: Codex withholds variables with that word from the
    /// commands it runs.
    public static let nonceKey = "ASTRA_WORKSPACE_RELAY_NONCE"

    /// What the helper writes. ASTRA does not run it: a file in `/tmp` can be
    /// rewritten by any process of the same user, so ASTRA reads the command
    /// from the helper process itself (`answer(arguments:directory:…)`), and
    /// the file only says that a call is waiting.
    public struct Request: Codable, Sendable {
        public var command: WorkspaceToolCLI.Command
        public var directory: String
    }

    /// Output travels as bytes, so that what a command prints cannot make the
    /// message larger than its limit.
    struct Reply: Codable, Sendable {
        var exitCode: Int32
        var stdout: Data
        var stderr: Data
    }

    static let maximumOutputBytes = 256 * 1024

    /// Answers one call from the helper's own arguments and folder, as the
    /// kernel reports them. Used by ASTRA, which holds the configuration.
    public static func answer(arguments: [String], directory: String, configuration: WorkspaceToolConfiguration) -> String {
        let output: WorkspaceToolCLI.Output
        if let command = try? WorkspaceToolCLI.parse(arguments), command != .help, command.secondsAreInRange {
            output = WorkspaceToolCLI.run(command, configuration: configuration, directory: directory)
        } else {
            output = .init(exitCode: 1, stderr: "ASTRA could not read this astra-workspace command. Restart ASTRA and try again.\n")
        }
        return encoded(output)
    }

    /// The reply, shortened until the message that carries it fits the
    /// transport: its bytes travel as base64 inside JSON, inside JSON again.
    static func encoded(_ output: WorkspaceToolCLI.Output, transportLimit: Int = HostControlBrokerFileDrop.maximumMessageBytes) -> String {
        var limit = maximumOutputBytes
        while true {
            let reply = Reply(
                exitCode: output.exitCode, stdout: shortened(output.stdout, limit: limit), stderr: shortened(output.stderr, limit: limit)
            )
            let line = (try? JSONEncoder().encode(reply)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            // The message adds the line, escaped once more, beside a token.
            let carried = (try? JSONEncoder().encode([line]).count) ?? Int.max
            if carried + 1_024 <= transportLimit || limit <= 1_024 { return line }
            limit /= 2
        }
    }

    /// The answer of a relay whose run was stopped or ended.
    public static let closedAnswer: String = {
        let reply = Reply(exitCode: 1, stdout: Data(), stderr: Data("This run was stopped or has ended, so the command was not run.\n".utf8))
        return (try? JSONEncoder().encode(reply)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }()

    /// Keeps the start and the end: the reason a command failed is usually last.
    static func shortened(_ text: String, limit: Int = maximumOutputBytes) -> Data {
        let data = Data(text.utf8)
        guard data.count > limit else { return data }
        let half = limit / 2
        let note = "\n… \(data.count - 2 * half) bytes left out. Write long output to a file in the project and read parts of it. …\n"
        return data.prefix(half) + Data(note.utf8) + data.suffix(half)
    }
}

struct WorkspaceCommandRelayClient {
    var directory: String
    var nonce: String

    init?(environment: [String: String]) {
        guard let directory = environment[WorkspaceCommandRelay.directoryKey], !directory.isEmpty,
              let nonce = environment[WorkspaceCommandRelay.nonceKey], !nonce.isEmpty else { return nil }
        self.directory = directory
        self.nonce = nonce
    }

    func run(_ command: WorkspaceToolCLI.Command, directory caller: String) -> WorkspaceToolCLI.Output {
        do {
            let request = try JSONEncoder().encode(WorkspaceCommandRelay.Request(command: command, directory: caller))
            let line = try HostControlBrokerFileDropClient.exchange(
                String(decoding: request, as: UTF8.self), directory: directory, token: nonce, timeout: command.replyTimeout
            )
            let reply = try JSONDecoder().decode(WorkspaceCommandRelay.Reply.self, from: Data(line.utf8))
            return .init(
                exitCode: reply.exitCode, stdout: String(decoding: reply.stdout, as: UTF8.self),
                stderr: String(decoding: reply.stderr, as: UTF8.self)
            )
        } catch HostControlBrokerFileDropError.timedOut {
            return .init(exitCode: 1, stderr: "ASTRA did not answer in time. The command may still be running in the container.\n")
        } catch {
            return .init(exitCode: 1, stderr: "\(WorkspaceToolCLI.unavailableMessage) ASTRA could not be reached for this run.\n")
        }
    }
}

extension DockerWorkspaceCommandExecutor {
    /// The programs on the container's `PATH`. Empty when it cannot be read.
    public func containerTools() -> Set<String> {
        let script = "IFS=:; for d in $PATH; do ls -1 \"$d\" 2>/dev/null; done; true"
        let result = runDockerCommand(
            arguments: ["exec", configuration.containerName, "sh", "-c", script], commandLabel: "docker exec", timeoutSeconds: 10
        )
        guard result.exitCode == 0 else { return [] }
        return Set(result.stdout.split(separator: "\n").map(String.init))
    }
}
