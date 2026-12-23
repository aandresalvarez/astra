import Foundation

/// Holds Docker's Compose plugin to the workspace folder while it reads a
/// project.
///
/// A Compose file is a project's own, and may come from a repository nobody
/// here wrote. It can name other files to read (`include`, `extends`, their
/// variable files, a `.env` that is a link), and what it reads there can end
/// up as a variable in a container whose image the same file names. Compose
/// follows those names before it answers, and YAML can spell them in ways a
/// text search misses. So the limit is on the process: macOS refuses to open
/// any file outside the folder, whatever asked for it.
enum ComposeReaderSandbox {
    /// Where macOS and the usual Docker installations keep programs. Nothing
    /// of the person's is in these. Not all of `/System`: the volume with the
    /// person's files is mounted inside it too.
    private static let programFolders = [
        "/System/Library", "/System/Cryptexes", "/System/Volumes/Preboot/Cryptexes",
        "/usr/lib", "/usr/share", "/usr/libexec", "/dev", "/private/var/db/dyld", "/private/var/db/timezone",
        "/opt/homebrew/bin", "/opt/homebrew/lib/docker", "/opt/homebrew/Cellar",
        "/usr/local/bin", "/usr/local/lib/docker", "/usr/local/libexec/docker", "/usr/local/Cellar"
    ]

    /// Paths are parameters, never part of the profile's text. Folders may be
    /// listed anywhere: Compose finds its own working directory that way, and
    /// a folder's names are nothing a project can take a value from.
    private static let profile = """
    (version 1)
    (allow default)
    (deny file-read-data)
    (allow file-read-data (vnode-type DIRECTORY)
    \(programFolders.map { "  (subpath \"\($0)\")" }.joined(separator: "\n"))
      (subpath (param "DOCKER")) (literal (param "PLUGIN"))
      (literal (param "SETTINGS")) (subpath (param "PLUGINS"))
      (subpath (param "FOLDER")))
    """

    /// The app `docker` is part of, which holds its plugins too, or `docker`
    /// itself. No other app is opened: one may keep a variable file of its own.
    static func installation(of docker: String) -> String {
        let real = ExecutionSandbox.canonicalize(docker) ?? docker
        guard let app = real.range(of: ".app/") else { return real }
        return String(real[..<app.upperBound].dropLast())
    }

    /// `docker arguments…`, able to open files of `folder` and what Docker
    /// itself needs, and no others. Of Docker's own folder that is the
    /// settings file, which says where plugins are, and the plugins.
    static func command(
        docker: String, arguments: [String], folder: String, environment: [String: String]
    ) -> (path: String, arguments: [String]) {
        let home = environment["HOME"] ?? NSHomeDirectory()
        let settings = environment["DOCKER_CONFIG"] ?? (home as NSString).appendingPathComponent(".docker")
        let plugins = (settings as NSString).appendingPathComponent("cli-plugins")
        let parameters = [
            ("DOCKER", installation(of: docker)), ("PLUGIN", (plugins as NSString).appendingPathComponent("docker-compose")),
            ("SETTINGS", (settings as NSString).appendingPathComponent("config.json")), ("PLUGINS", plugins), ("FOLDER", folder)
        ]
        // The kernel judges a file by its real path.
        return (
            ExecutionSandbox.sandboxExecPath,
            parameters.flatMap { ["-D", "\($0.0)=\(ExecutionSandbox.canonicalize($0.1) ?? $0.1)"] } + ["-p", profile, docker] + arguments
        )
    }
}
