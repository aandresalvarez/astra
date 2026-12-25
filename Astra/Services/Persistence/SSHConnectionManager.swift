import Foundation
import ASTRACore
import os

/// An SSH connection configuration stored in the workspace folder.
public struct SSHConnection: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String           // friendly label, e.g. "dev-server"
    public var host: String           // hostname or IP
    public var user: String           // SSH username
    public var port: Int              // default 22
    public var remotePath: String     // remote working directory
    public var keyPath: String        // path to SSH private key (empty = default)
    public var configAlias: String    // SSH config Host alias (e.g. "dev-workbench"), used for connections with ProxyCommand
    public var lastTestedAt: Date?
    public var lastTestResult: Bool?

    public init(
        name: String = "",
        host: String = "",
        user: String = "",
        port: Int = 22,
        remotePath: String = "~",
        keyPath: String = "",
        configAlias: String = ""
    ) {
        self.id = UUID()
        self.name = name
        self.host = host
        self.user = user
        self.port = port
        self.remotePath = remotePath
        self.keyPath = keyPath
        self.configAlias = configAlias
    }

    public var displayLabel: String {
        if !name.isEmpty { return name }
        return "\(user)@\(host):\(remotePath)"
    }

    public var sshTarget: String {
        "\(user)@\(host)"
    }

    /// Everything `ssh` needs before the remote command: the config alias
    /// (which carries ProxyCommand and the rest), or the port, identity, and
    /// `user@host` an alias-less connection depends on. The connection test
    /// and the agent's instructions both use it, so a connection that tests
    /// green is never described to the agent without its port or key.
    public func sshDestinationArguments(expandingTilde: Bool) -> [String] {
        if !configAlias.isEmpty { return [configAlias] }
        var args: [String] = []
        if port != 22 { args += ["-p", "\(port)"] }
        if !keyPath.isEmpty {
            args += ["-i", expandingTilde ? (keyPath as NSString).expandingTildeInPath : keyPath]
        }
        return args + [sshTarget]
    }

    /// `ssh` reads a word that starts with `-` as an option, and an option can
    /// name a program to run (`-oProxyCommand=…`). Some callers trim the value
    /// first, so leading spaces do not hide it.
    public static func isReadAsOption(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("-")
    }

    /// Whether a part of the destination could be read as an option.
    public var hasOptionAsDestination: Bool {
        [host, user, configAlias].contains(where: Self.isReadAsOption)
    }
}

/// Manages SSH connections stored as a JSON file in the workspace folder.
public enum SSHConnectionManager {
    private static let emptyConnectionsFileMaximumByteCount = 4
    private static let reportedRefusals = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])
    public static let defaultFileWriter: any SSHConnectionFileWriting = AtomicSSHConnectionFileWriter()

    public static func connectionsFilePath(for workspacePath: String) -> String {
        WorkspaceFileLayout.sshConnectionsFile(for: workspacePath)
    }

    public static func hasStoredConnections(workspacePath: String) -> Bool {
        guard !workspacePath.isEmpty else { return false }
        let broker = HostFileAccessBroker()
        let workspaceRoot = URL(fileURLWithPath: workspacePath, isDirectory: true)
        return connectionFilePaths(for: workspacePath).contains { path in
            let url = URL(fileURLWithPath: path)
            guard let fileSize = broker.fileSize(
                at: url,
                intent: .astraManagedStorage(root: workspaceRoot)
            ) else {
                return false
            }
            return fileSize > emptyConnectionsFileMaximumByteCount
        }
    }

    public static func load(workspacePath: String) -> [SSHConnection] {
        migrateLegacyConnectionsIfNeeded(workspacePath: workspacePath)
        return readConnections(at: connectionsFilePath(for: workspacePath), workspacePath: workspacePath)
    }

    /// Projection must not migrate domain files as a side effect. Prefer the
    /// canonical file, falling back to the legacy location without moving it.
    public static func loadForExport(workspacePath: String) -> [SSHConnection] {
        guard let path = connectionFilePaths(for: workspacePath).first(where: {
            FileManager.default.fileExists(atPath: $0)
        }) else { return [] }
        return readConnections(at: path, workspacePath: workspacePath)
    }

    private static func readConnections(at path: String, workspacePath: String) -> [SSHConnection] {
        let hostFileAccess = HostFileAccessBroker()
        guard let data = try? hostFileAccess.readData(
            at: URL(fileURLWithPath: path),
            intent: .astraManagedStorage(root: URL(fileURLWithPath: workspacePath, isDirectory: true))
        ) else { return [] }
        let stored = (try? JSONDecoder().decode([SSHConnection].self, from: data)) ?? []
        // The file lies in the checkout, where a container or a commit can
        // change it. Such a connection reaches no caller.
        let usable = stored.filter { !$0.hasOptionAsDestination }
        // Said once for each content: admission reads the file on every pass.
        if usable.count != stored.count, reportedRefusals.withLock({ $0.updateValue(data, forKey: path) }) != data {
            AuditLoggingSeam.required.audit(.sshConnectionRefused, category: "Persistence", fields: [
                "reason": "destination_read_as_option",
                "count": String(stored.count - usable.count)
            ], level: .warning)
        }
        return usable
    }

    private static func connectionFilePaths(for workspacePath: String) -> [String] {
        [
            WorkspaceFileLayout.sshConnectionsFile(for: workspacePath),
            WorkspaceFileLayout.legacySSHConnectionsFile(for: workspacePath)
        ].reduce(into: []) { paths, path in
            guard !path.isEmpty, !paths.contains(path) else { return }
            paths.append(path)
        }
    }

    public static func save(
        _ connections: [SSHConnection],
        workspacePath: String,
        fileWriter: any SSHConnectionFileWriting = defaultFileWriter
    ) {
        try? saveOrThrow(connections, workspacePath: workspacePath, fileWriter: fileWriter)
    }

    /// Persists the connections, surfacing an encode or write failure instead of
    /// swallowing it. Callers with a transactional contract (e.g. the portable
    /// workspace import, which must roll back if any resource fails to persist)
    /// use this; the fire-and-forget `save` above delegates here.
    public static func saveOrThrow(
        _ connections: [SSHConnection],
        workspacePath: String,
        fileWriter: any SSHConnectionFileWriting = defaultFileWriter
    ) throws {
        WorkspaceFileLayout.ensureSupportDirectory(for: workspacePath)
        let path = connectionsFilePath(for: workspacePath)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(connections)
        try fileWriter.writeAtomically(data, to: URL(fileURLWithPath: path))
    }

    /// What the connections file was before a change that may be rolled back.
    public enum Snapshot: Equatable, Sendable {
        case absent
        case file(Data)
        /// A link, as an externally managed connections file can be. Writing
        /// replaces the link with a file, so a rollback recreates the link to
        /// the same destination, dangling or not, and never writes through it.
        case link(destination: String)
    }

    /// The connections file as it is now, so a caller whose change may be
    /// rolled back can put it back. A file that exists but can't be read
    /// throws, since restoring "no file" would delete it.
    public static func snapshot(workspacePath: String) throws -> Snapshot {
        guard !workspacePath.isEmpty else { return .absent }
        let path = connectionsFilePath(for: workspacePath)
        // Without following links: a link, even a dangling one, is recorded
        // as itself. Only a confirmed missing file is absent; any other stat
        // failure stops the change, since restoring "absent" would delete it.
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: path)
        } catch {
            if WorkspaceFileLayout.isMissingFile(error) { return .absent }
            throw error
        }
        if attributes[.type] as? FileAttributeType == .typeSymbolicLink {
            return .link(destination: try FileManager.default.destinationOfSymbolicLink(atPath: path))
        }
        return .file(try HostFileAccessBroker().readData(
            at: URL(fileURLWithPath: path),
            intent: .astraManagedStorage(root: URL(fileURLWithPath: workspacePath, isDirectory: true))
        ))
    }

    /// Puts back a `snapshot`: its file, its link, or no file at all.
    /// Throws when it couldn't be put back. No file is put back by removing
    /// whatever is there, never by a stat that may fail for another reason
    /// than a missing file.
    public static func restore(
        _ snapshot: Snapshot, workspacePath: String, fileWriter: any SSHConnectionFileWriting = defaultFileWriter
    ) throws {
        guard !workspacePath.isEmpty else { return }
        let url = URL(fileURLWithPath: connectionsFilePath(for: workspacePath))
        switch snapshot {
        case .file(let data):
            try fileWriter.writeAtomically(data, to: url)
        case .absent:
            do {
                try FileManager.default.removeItem(at: url)
            } catch where WorkspaceFileLayout.isMissingFile(error) {}
        case .link(let destination):
            // Only a file confirmed missing is nothing to replace; one that
            // can't be checked stops the restore.
            let current: [FileAttributeKey: Any]?
            do {
                current = try FileManager.default.attributesOfItem(atPath: url.path)
            } catch where WorkspaceFileLayout.isMissingFile(error) {
                current = nil
            }
            if current?[.type] as? FileAttributeType == .typeSymbolicLink,
               (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == destination { return }
            if current != nil { try FileManager.default.removeItem(at: url) }
            try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: destination)
        }
    }

    /// Keeps a `snapshot` that `restore` couldn't put back beside the
    /// connections file, under a dated name nothing loads, and returns its
    /// path. It is never applied on its own: replaying it later could
    /// overwrite edits made in between. Nil when there was no file to keep.
    public static func preserveUnrestored(_ snapshot: Snapshot, workspacePath: String, now: Date = Date()) throws -> String? {
        let file = connectionsFilePath(for: workspacePath)
        guard !file.isEmpty else { return nil }
        let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "-")
        let copy = file + ".unrestored-" + stamp
        switch snapshot {
        case .absent:
            return nil
        case .file(let data):
            try data.write(to: URL(fileURLWithPath: copy), options: .withoutOverwriting)
        case .link(let destination):
            try FileManager.default.createSymbolicLink(atPath: copy, withDestinationPath: destination)
        }
        return copy
    }

    private static func migrateLegacyConnectionsIfNeeded(workspacePath: String) {
        let canonical = WorkspaceFileLayout.sshConnectionsFile(for: workspacePath)
        let legacy = WorkspaceFileLayout.legacySSHConnectionsFile(for: workspacePath)
        guard !canonical.isEmpty,
              canonical != legacy,
              !FileManager.default.fileExists(atPath: canonical),
              FileManager.default.fileExists(atPath: legacy) else {
            return
        }

        do {
            WorkspaceFileLayout.ensureSupportDirectory(for: workspacePath)
            try FileManager.default.moveItem(atPath: legacy, toPath: canonical)
            AuditLoggingSeam.required.audit(.workspaceStoreMigrated, category: "Persistence", fields: [
                "resource": "ssh_connections",
                "result": "completed"
            ])
        } catch {
            AuditLoggingSeam.required.audit(.workspaceStoreMigrated, category: "Persistence", fields: [
                "resource": "ssh_connections",
                "result": "failed",
                "error_type": String(describing: type(of: error))
            ], level: .error)
        }
    }

    /// Parsed host entry from an SSH config file.
    public struct SSHConfigHost: Identifiable {
        public let id = UUID()
        public let name: String
        public let hostname: String
        public let user: String
        public let port: Int
        public let identityFile: String
        public let hasProxyCommand: Bool
    }

    /// Parse hosts from an SSH config file (e.g., ~/.ssh/config).
    public static func parseSSHConfig(at path: String) -> [SSHConfigHost] {
        let expandedPath = (path as NSString).expandingTildeInPath
        guard let content = try? HostFileAccessBroker().readString(
            at: URL(fileURLWithPath: expandedPath),
            encoding: .utf8,
            intent: .explicitUserSelection
        ) else { return [] }
        return parseSSHConfig(from: content)
    }

    /// Parse hosts from an SSH config string.
    public static func parseSSHConfig(from content: String) -> [SSHConfigHost] {
        var hosts: [SSHConfigHost] = []
        var currentName: String?
        var hostname = ""
        var user = ""
        var port = 22
        var identityFile = ""
        var hasProxy = false

        func flushHost() {
            if let name = currentName, !name.contains("*") {
                hosts.append(SSHConfigHost(
                    name: name,
                    hostname: hostname.isEmpty ? name : hostname,
                    user: user,
                    port: port,
                    identityFile: identityFile,
                    hasProxyCommand: hasProxy
                ))
            }
            currentName = nil
            hostname = ""
            user = ""
            port = 22
            identityFile = ""
            hasProxy = false
        }

        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            let parts = trimmed.split(separator: " ", maxSplits: 1).map { String($0) }
            guard parts.count == 2 else { continue }

            let key = parts[0].lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespaces)

            switch key {
            case "host":
                flushHost()
                currentName = value
            case "hostname":
                hostname = value
            case "user":
                user = value
            case "port":
                port = Int(value) ?? 22
            case "identityfile":
                identityFile = value
            case "proxycommand":
                hasProxy = true
            default:
                break
            }
        }
        flushHost()

        return hosts
    }

    /// Convert a parsed SSH config host into an SSHConnection.
    public static func connectionFromConfig(_ host: SSHConfigHost, remotePath: String = "~") -> SSHConnection {
        SSHConnection(
            name: host.name,
            host: host.hostname,
            user: host.user,
            port: host.port,
            remotePath: remotePath,
            keyPath: host.identityFile,
            configAlias: host.hasProxyCommand ? host.name : ""
        )
    }

    /// What `test` gives `ssh`. The config alias when there is one, so
    /// ProxyCommand and other config directives are applied. `--` ends the
    /// options, so the destination is never one.
    static func testArguments(for connection: SSHConnection) -> [String] {
        let destination = connection.sshDestinationArguments(expandingTilde: true)
        return ["-o", "ConnectTimeout=30", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes"]
            + destination.dropLast() + ["--"] + destination.suffix(1) + ["echo", "ok"]
    }

    /// Test an SSH connection by running `ssh -o ConnectTimeout=5 <target> echo ok`.
    public static func test(_ connection: SSHConnection) async -> (success: Bool, message: String) {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = testArguments(for: connection)

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            do {
                try process.run()
            } catch {
                continuation.resume(returning: (false, "Failed to start SSH: \(error.localizedDescription)"))
                return
            }

            process.waitUntilExit()

            let stdout = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let stderr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            if process.terminationStatus == 0 && stdout.contains("ok") {
                continuation.resume(returning: (true, "Connected successfully"))
            } else {
                let msg = stderr.isEmpty ? "Connection failed (exit \(process.terminationStatus))" : String(stderr.prefix(200))
                continuation.resume(returning: (false, msg))
            }
        }
    }
}

public protocol SSHConnectionFileWriting {
    func writeAtomically(_ data: Data, to url: URL) throws
}

public struct AtomicSSHConnectionFileWriter: SSHConnectionFileWriting {
    public func writeAtomically(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic])
    }
}
