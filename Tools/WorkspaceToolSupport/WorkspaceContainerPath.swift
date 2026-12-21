import Foundation

extension WorkspaceToolConfiguration {
    /// Whether `text` starts with a path of one of the container's own mounts.
    /// A project can put its checkout at a path that looks like the Mac's, even
    /// inside the Mac folder it comes from, and then the container's is meant.
    ///
    /// `hostPath` limits it to mounts at that path or below: a mount above it
    /// does not stop the Mac's folder from being mapped.
    func startsWithContainerPath(_ text: Substring, atOrBelow hostPath: String? = nil) -> Bool {
        mounts.contains { mount in
            let trimmed = mount.containerPath.trimmingCharacters(in: .whitespacesAndNewlines)
            let root = trimmed.count > 1 && trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
            guard !root.isEmpty, text.hasPrefix(root) else { return false }
            if let hostPath, root != hostPath, !root.hasPrefix(hostPath + "/") { return false }
            guard let next = text.dropFirst(root.count).first else { return true }
            return next.isWhitespace || "/'\"`;&|),]".contains(next)
        }
    }
}
