import Foundation

/// Looks for a program that a capability needs, without running it.
enum CapabilityProgramFinder {
    /// Its path, or nil when this Mac does not have it. Only the first word is
    /// the program: what stands behind it is for the program.
    static func path(of program: String) async -> String? {
        guard let command = CapabilityFormProgram(program)?.command else { return nil }
        return await MCPServerCheck.away {
            // Only a name needs the PATH, which can ask the person's shell.
            path(of: command, environment: command.contains("/") ? [:] : RuntimeProcessEnvironment.enriched())
        }
    }

    /// A name is looked for as a task finds it: in the order of its PATH, which
    /// is not the short one of an app opened from the Dock. Then in the places
    /// that ASTRA knows. A path is taken as it is.
    static func path(
        of command: String, environment: [String: String], fileManager: FileManager = .default
    ) -> String? {
        guard !command.isEmpty else { return nil }
        if command.contains("/") {
            let path = (command as NSString).expandingTildeInPath
            return path.hasPrefix("/") && isProgram(path, fileManager) ? path : nil
        }
        let folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return (folders + RuntimePathResolver.defaultExecutableSearchDirectories).lazy
            .filter { $0.hasPrefix("/") }
            .map { ($0 as NSString).appendingPathComponent(command) }
            .first { isProgram($0, fileManager) }
    }

    /// A folder can also be "executable", which only means that it opens.
    private static func isProgram(_ path: String, _ fileManager: FileManager) -> Bool {
        var isFolder: ObjCBool = false
        return fileManager.fileExists(atPath: path, isDirectory: &isFolder) && !isFolder.boolValue
            && fileManager.isExecutableFile(atPath: path)
    }
}
