import Foundation
import Testing

/// Guards the rule behind `HostGitSafety`: a function that starts Git, or a
/// `gh` that starts Git itself, on the Mac takes its settings from that
/// helper.
///
/// A checkout's own Git settings can name programs, and anything that can
/// write the checkout can write those settings, a container included. One
/// `git status` started without the helper runs them as the macOS user.
///
/// The scan looks for the ways this codebase names the program it is about
/// to start: a path ending in `/git`, an argument list that begins with
/// `"git"`, and a lookup of `git` or `gh` by name. Words such as
/// `case "git":` in code that reads command text are none of these. It is
/// per function, because a file that already uses the helper once is the
/// likeliest place for a call that forgets it.
///
/// What it cannot see: a second launch without the helper in a function that
/// also has one with it, Git inside a shell command string, and a path built
/// from pieces. Whether the helper itself works is pinned in
/// `Tests/HostGitSafetyTests.swift`.
@Suite("Host Git launch fitness")
struct HostGitLaunchFitnessTests {
    /// Lists the configuration the helper decides on, so it cannot ask it.
    private let helperFile = "Astra/Services/Git/HostGitSafety.swift"

    private let scanRoots = ["Astra", "ASTRACore", "ASTRAGitContracts/Sources", "ASTRALogging", "AppExecutable", "Tools"]

    /// Functions that name the program and do not need the helper, with the
    /// reason. `?` is a declaration outside any function.
    private let exempt: [String: String] = [
        "Astra/Services/Capabilities/GitHubRepositoryAccessRepairCoordinator.swift#start":
            "Finds `gh` for its account and API commands, which are not started in a checkout.",
        "Astra/Services/Capabilities/PluginSources.swift#?":
            "Plugin sources: private clones, with stricter settings of their own.",
        "Astra/Services/Git/GitService.swift#workspaceAppPullRequestJSON":
            "`gh` names the repository in its arguments and is not started in a checkout.",
        "Astra/Services/Runtime/CopilotModelAvailabilityService.swift#ghToken":
            "`gh auth token`, not started in a checkout.",
        "Astra/Services/Runtime/HostControlPlaneMCPProjection.swift#environmentVariables":
            "Tells the host-control helper where `gh` is; that helper sets the environment when it runs it.",
        "Astra/Services/Tasks/AgentCommandActivity.swift#?":
            "A list of program names, compared with command text."
    ]

    @Test("Every function that starts Git on the Mac takes its settings from HostGitSafety")
    func everyGitLaunchUsesTheHelper() throws {
        let root = repositoryRoot()
        #expect(
            FileManager.default.fileExists(atPath: root.appendingPathComponent(helperFile).path),
            "HostGitSafety moved; update `helperFile` or this scan exempts nothing."
        )

        var bare: [String: [Int]] = [:]
        var protected = 0
        for scanRoot in scanRoots {
            for file in try swiftFiles(under: root.appendingPathComponent(scanRoot)) {
                let relative = String(file.path.dropFirst(root.path.count + 1))
                guard relative != helperFile else { continue }
                for site in Self.launches(in: try String(contentsOf: file, encoding: .utf8)) {
                    if site.usesHelper {
                        protected += 1
                    } else {
                        bare["\(relative)#\(site.function)", default: []].append(site.line)
                    }
                }
            }
        }
        #expect(protected > 10, "The scan found almost no Git launches, so it has stopped recognising them.")

        let violations = bare.filter { exempt[$0.key] == nil }
            .map { "\($0.key) (line \($0.value.map(String.init).joined(separator: ", ")))" }
        #expect(
            violations.isEmpty,
            """
            These functions name Git, or a `gh` that starts Git, without `HostGitSafety`. A \
            repository's own settings could then run a program on the Mac. Take the arguments and \
            environment from `HostGitSafety.prepared(checkout:arguments:)`, or the environment from \
            `HostGitSafety.environment(checkout:)` for `gh`. If it never runs in a checkout, add it \
            to `exempt` with the reason: \(violations.sorted())
            """
        )

        let stale = exempt.keys.filter { bare[$0] == nil }
        #expect(stale.isEmpty, "These no longer need an exemption; remove them from `exempt`: \(stale.sorted())")
    }

    /// The scan is text-based, so it is only worth what it catches.
    @Test("The scan recognises each way Git is started, and what is not a launch")
    func theScanRecognisesLaunches() {
        func bare(_ source: String) -> [String] {
            Self.launches(in: source).filter { !$0.usesHelper }.map(\.function)
        }

        #expect(bare(#"""
            func byPath() {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            }
            func byHomebrewPath() async {
                await runner.run(path: "/opt/homebrew/bin/git", args: arguments)
            }
            func throughEnv() {
                process.arguments = ["git", "-C", checkout] + arguments
            }
            func throughEnvAlone() {
                process.arguments = ["git"] + arguments
            }
            func byName() {
                let git = RuntimePathResolver.detectExecutablePath(named: "git")
                let gh = detectExecutable("gh")
            }
            """#) == ["byPath", "byHomebrewPath", "throughEnv", "throughEnvAlone", "byName", "byName"])

        // The helper in one function does not cover its neighbour, and a
        // comment or the helper's name alone is not a call.
        #expect(bare(#"""
            func covered(
                at path: String
            ) async {
                let safe = await HostGitSafety.prepared(checkout: path, arguments: arguments)
                run("/usr/bin/git", safe.arguments, safe.environment)
            }
            func neighbour() {
                // HostGitSafety.prepared(checkout: path, arguments: []) is for others.
                let settings: HostGitSafety.Setting? = nil
                run("/usr/bin/git", arguments)
            }
            func relayed() {
                run(["git"] + arguments, HostControlGitSafety.environment(directory: path, base: base))
            }
            """#) == ["neighbour"])

        #expect(Self.launches(in: #"""
            func reads(_ command: String) {
                switch program {
                case "git": return
                default: break
                }
                // Not "/usr/bin/git" either.
                let isGit = program == "/usr/bin/git" || command == "git status"
                let transports = ["file", "git", "ssh"]
                let folder = path.appendingPathComponent(".git")
            }
            """#).isEmpty)
    }

    struct Site: Equatable {
        let line: Int
        let function: String
        let usesHelper: Bool
    }

    /// Each line that names Git as a program to start. The enclosing function
    /// is the nearest less-indented `func`, and it ends at the next closing
    /// brace with its own indentation, which this codebase's formatting makes
    /// reliable.
    static func launches(in source: String) -> [Site] {
        // `strstr` first: nearly every file and line stops here, and a
        // `String` search of all the sources takes seconds.
        func mayNameGit(_ text: String) -> Bool {
            strstr(text, #"git""#) != nil || strstr(text, #""gh""#) != nil
        }
        guard mayNameGit(source) else { return [] }
        let launch = #"(?<![=!]= )"/[^"\s]*/git"|\[\s*"git"\s*[,\]]|\bdetectExecutable(?:Path)?\(\s*(?:named:\s*)?"(?:git|gh)""#
        let helper = #"\bHost(?:Control)?GitSafety\.(?:prepared|invocation|fixed|environment|listingArguments)\("#
        func matches(_ line: String, _ pattern: String) -> Bool {
            line.range(of: pattern, options: .regularExpression) != nil
        }
        func indent(_ line: String) -> Int { line.prefix { $0 == " " }.count }

        // Comment lines are blanked, so the line numbers still match.
        let lines = source.components(separatedBy: "\n").map {
            $0.drop { $0 == " " }.hasPrefix("//") ? "" : $0
        }
        return lines.indices.compactMap { index in
            guard mayNameGit(lines[index]), matches(lines[index], launch) else { return nil }
            let depth = indent(lines[index])
            guard let start = lines[..<index].lastIndex(where: {
                indent($0) < depth && matches($0, #"\bfunc\s+\w+"#)
            }) else {
                return Site(line: index + 1, function: "?", usesHelper: false)
            }
            let end = lines[index...].firstIndex { indent($0) == indent(lines[start]) && $0.hasSuffix("}") }
                ?? lines.count - 1
            let name = lines[start].range(of: #"func\s+\w+"#, options: .regularExpression)
                .map { String(lines[start][$0].dropFirst(4)).trimmingCharacters(in: .whitespaces) }
            return Site(
                line: index + 1, function: name ?? "?",
                usesHelper: lines[start...end].contains { matches($0, helper) }
            )
        }
    }

    // MARK: - Files

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func swiftFiles(under root: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }
        return try enumerator.compactMap { item in
            guard let url = item as? URL, url.pathExtension == "swift" else { return nil }
            return try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true ? url : nil
        }
    }
}
