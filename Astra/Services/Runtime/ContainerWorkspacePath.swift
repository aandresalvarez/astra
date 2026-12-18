import Foundation
import ASTRACore

/// Where a checkout may be mounted inside a container.
enum ContainerWorkspacePath {
    static let fallback = "/workspace"

    /// Hiding one of these breaks the container, or ASTRA mounts something of
    /// its own there or below.
    private static let exact: Set<String> = [
        "/", "/usr", "/usr/local", "/var", "/mnt", "/root", "/root/.config"
    ]
    private static let trees = [
        "/bin", "/boot", "/dev", "/etc", "/lib", "/lib32", "/lib64", "/proc", "/run", "/sbin", "/sys",
        "/usr/bin", "/usr/lib", "/usr/sbin", "/usr/local/bin", "/usr/local/lib",
        "/astra", "/mnt/astra", ExecutionEnvironmentCredentialProjection.gcpADCContainerPath
    ]

    /// The path as ASTRA will pass it to Docker, or `nil` when it cannot be
    /// used. A `:` or `,` would change what `--volume` means.
    static func normalized(_ path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"),
              trimmed.rangeOfCharacter(from: CharacterSet(charactersIn: ":,\"\\").union(.newlines)) == nil,
              !trimmed.contains("${") else { return nil }
        var parts: [Substring] = []
        for part in trimmed.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        let path = "/" + parts.joined(separator: "/")
        guard !exact.contains(path),
              !trees.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else { return nil }
        return path
    }
}
