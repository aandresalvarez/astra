import Foundation
import Testing
import ASTRACore
import WorkspaceToolSupport
@testable import ASTRAPersistence

/// `ssh` reads a word that starts with `-` as an option, and an option can run
/// a program. The connections file lies in the checkout, where others write.
@Suite("SSH destination is never an option")
struct SSHDestinationOptionTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("astra-ssh-option-\(UUID().uuidString)")

    @Test("A connection whose destination starts with a dash is dropped when the file is read")
    func refusedAtLoad() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func connection(_ name: String, host: String = "h", user: String = "u", alias: String = "") -> SSHConnection {
            SSHConnection(name: name, host: host, user: user, configAlias: alias)
        }
        SSHConnectionManager.save([
            connection("plain"), connection("alias", alias: "dev-box"), connection("inner dash", host: "a-b", user: "c-d"),
            connection("1", alias: "-oProxyCommand=touch x"), connection("2", alias: " -oProxyCommand=touch x"),
            connection("3", host: "-h"), connection("4", user: "-oProxyCommand=touch x")
        ], workspacePath: folder.path)
        let kept = ["plain", "alias", "inner dash"]
        #expect(SSHConnectionManager.load(workspacePath: folder.path).map(\.name) == kept)
        #expect(SSHConnectionManager.loadForExport(workspacePath: folder.path).map(\.name) == kept)
    }

    @Test("Each call ends the options before the destination")
    func argumentOrder() {
        let direct = SSHConnection(name: "a", host: "h", user: "u", port: 2222, keyPath: "/k")
        #expect(Array(SSHConnectionManager.testArguments(for: direct).suffix(8)) == ["-p", "2222", "-i", "/k", "--", "u@h", "echo", "ok"])
        let transport = SSHRemoteWorkspaceJobTransport.arguments(for: Self.job(direct))
        #expect(Array(transport.suffix(8)) == ["-p", "2222", "-i", "/k", "--", "u@h", "sh", "-s"])
        let alias = SSHConnection(name: "a", host: "h", user: "u", configAlias: "box")
        #expect(Array(SSHConnectionManager.testArguments(for: alias).suffix(4)) == ["--", "box", "echo", "ok"])
        #expect(Array(SSHRemoteWorkspaceJobTransport.arguments(for: Self.job(alias)).suffix(4)) == ["--", "box", "sh", "-s"])
    }

    @Test("The real ssh runs nothing for one that did not come from the file")
    func realClient() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let marker = folder.appendingPathComponent("ran").path
        let connection = SSHConnection(name: "a", host: "h", user: "u", configAlias: "-oProxyCommand=touch '\(marker)'")
        #expect(await SSHConnectionManager.test(connection).success == false)
        #expect(!FileManager.default.fileExists(atPath: marker))
        let reply = SSHRemoteWorkspaceJobTransport(sshExecutable: "/usr/bin/ssh")
            .run(connection: Self.job(connection), script: "true", timeoutSeconds: 20)
        #expect(reply.exitCode == 255 && !reply.timedOut)
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

    private static func job(_ connection: SSHConnection) -> RemoteWorkspaceJobConnection {
        RemoteWorkspaceJobConnection(
            id: "1", name: connection.name, target: "t", arguments: connection.sshDestinationArguments(expandingTilde: true)
        )
    }
}
