import Foundation
import Testing
import ASTRACore
@testable import ASTRA
@testable import ASTRAGitContracts
@testable import HostControlToolSupport

/// A repository's own Git settings can name programs. These tests build a
/// repository that names one for everything Git can be made to run, send it
/// through each way ASTRA starts Git on the Mac, and check that none ran.
/// Each program only creates an empty file named after itself.
@Suite("Host Git runs no program a repository names", .serialized)
struct HostGitSafetyTests {
    // MARK: - The trapped repository

    private struct Trapped {
        let root: URL
        let checkout: URL
        let marks: URL
        let programs: URL

        /// The programs that ran, by name.
        func fired() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: marks.path)) ?? []).sorted()
        }

        /// A program that leaves a file named `name` and then runs `body`.
        func program(_ name: String, body: String = "") throws -> String {
            let url = programs.appendingPathComponent(name)
            let script = "#!/bin/sh\n: > '\(marks.path)/\(name)'\n\(body)\nexit 0\n"
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url.path
        }

        /// The person's own configuration for this test: a file of its own,
        /// so the tests never read or depend on the real one.
        var ownConfiguration: URL { root.appendingPathComponent("own.gitconfig") }

        var environment: [String: String] {
            [
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "HOME": root.path,
                "GIT_CONFIG_GLOBAL": ownConfiguration.path,
                "GIT_CONFIG_NOSYSTEM": "1"
            ]
        }
    }

    private static let hooks = [
        "pre-commit", "prepare-commit-msg", "commit-msg", "post-commit", "post-checkout", "post-index-change",
        "reference-transaction", "pre-push", "post-merge", "pre-rebase", "post-rewrite", "pre-merge-commit"
    ]

    /// One commit, one changed file, and every trap set.
    private func trapped() throws -> Trapped {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-host-git-\(UUID().uuidString)", isDirectory: true).standardizedFileURL
        let repository = Trapped(
            root: root,
            checkout: root.appendingPathComponent("repo", isDirectory: true),
            marks: root.appendingPathComponent("marks", isDirectory: true),
            programs: root.appendingPathComponent("programs", isDirectory: true)
        )
        for folder in [repository.checkout, repository.marks, repository.programs] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try "".write(to: repository.ownConfiguration, atomically: true, encoding: .utf8)
        let checkout = repository.checkout
        try plainGit(["init", "-q", "-b", "main"], in: checkout)
        try "one\n".write(to: checkout.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        // No attribute names a driver for this one, so `diff.external` is
        // what a diff of it runs.
        try "one\n".write(to: checkout.appendingPathComponent("plain.md"), atomically: true, encoding: .utf8)
        try "*.txt filter=trap diff=trap merge=trap\n"
            .write(to: checkout.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
        for (key, value) in [("user.name", "ASTRA Tests"), ("user.email", "astra-tests@example.invalid"),
                             ("commit.gpgsign", "false")] {
            try plainGit(["config", key, value], in: checkout)
        }
        try plainGit(["add", "-A"], in: checkout)
        try plainGit(["commit", "-q", "-m", "init"], in: checkout)

        let settings: [(String, String)] = [
            ("core.fsmonitor", try repository.program("fsmonitor")),
            ("filter.trap.clean", try repository.program("filter-clean", body: "cat")),
            ("filter.trap.smudge", try repository.program("filter-smudge", body: "cat")),
            ("filter.trap.required", "true"),
            ("diff.external", try repository.program("diff-external")),
            ("diff.trap.textconv", try repository.program("diff-textconv", body: "cat \"$1\"")),
            ("diff.trap.command", try repository.program("diff-command")),
            ("merge.trap.driver", try repository.program("merge-driver") + " %A"),
            ("core.sshCommand", try repository.program("ssh-command")),
            ("core.askPass", try repository.program("askpass")),
            ("credential.helper", try repository.program("credential-helper")),
            ("credential.https://example.invalid.helper", try repository.program("credential-helper-for-host")),
            ("gpg.program", try repository.program("gpg")),
            ("core.editor", try repository.program("editor")),
            ("sequence.editor", try repository.program("sequence-editor")),
            ("core.pager", try repository.program("pager")),
            ("core.gitProxy", try repository.program("git-proxy")),
            ("core.alternateRefsCommand", try repository.program("alternate-refs")),
            ("protocol.ext.allow", "always")
        ]
        for (key, value) in settings {
            try plainGit(["config", key, value], in: checkout)
        }
        for hook in Self.hooks {
            let program = try repository.program("hook-\(hook)")
            try FileManager.default.copyItem(
                atPath: program, toPath: checkout.appendingPathComponent(".git/hooks/\(hook)").path)
        }
        // A changed file makes `status` and `diff` read its content, which
        // is when a clean filter runs.
        for name in ["tracked.txt", "plain.md"] {
            try "one\ntwo\n".write(to: checkout.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try #require(repository.fired().isEmpty, "setting the traps must not spring them")
        return repository
    }

    /// Git with nothing from ASTRA: how the fixture is built, and how the
    /// control proves the traps are live. Never with the real configuration:
    /// the person's hooks or template would change the fixture.
    @discardableResult
    private func plainGit(_ arguments: [String], in url: URL, environment: [String: String]? = nil) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", url.path] + arguments
        var isolated = ProcessInfo.processInfo.environment
        isolated["GIT_CONFIG_GLOBAL"] = "/dev/null"
        isolated["GIT_CONFIG_NOSYSTEM"] = "1"
        isolated["GIT_TEMPLATE_DIR"] = nil
        process.environment = GitLocalEnvironment.scrubbing(environment ?? isolated)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Git as ASTRA starts it, with the test's own configuration standing in
    /// for the person's.
    @discardableResult
    private func safeGit(
        _ arguments: [String], in repository: Trapped, input: String? = nil, extra: [String: String] = [:]
    ) async throws -> (status: Int32, output: String) {
        let base = repository.environment.merging(extra) { $1 }
        let safe = await HostGitSafety.prepared(checkout: repository.checkout.path, arguments: arguments, environment: base)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", repository.checkout.path] + safe.arguments
        process.environment = safe.environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let inputPipe = Pipe()
        process.standardInput = input == nil ? FileHandle.nullDevice : inputPipe
        try process.run()
        if let input {
            inputPipe.fileHandleForWriting.write(Data(input.utf8))
            try? inputPipe.fileHandleForWriting.close()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    // MARK: - The traps are real

    @Test("Without ASTRA's settings the same repository runs its programs")
    func controlTrapsAreLive() throws {
        let repository = try trapped()
        try plainGit(["status", "--porcelain"], in: repository.checkout, environment: repository.environment)
        try plainGit(["diff"], in: repository.checkout, environment: repository.environment)
        try plainGit(["add", "-A"], in: repository.checkout, environment: repository.environment)
        try plainGit(["commit", "-q", "-m", "two"], in: repository.checkout, environment: repository.environment)
        try plainGit(["log", "-p", "-1"], in: repository.checkout, environment: repository.environment)
        let fired = repository.fired()
        for expected in ["fsmonitor", "filter-clean", "diff-external", "diff-command", "diff-textconv",
                         "hook-pre-commit", "hook-reference-transaction"] {
            #expect(fired.contains(expected), "\(expected) did not run, so the test would prove nothing")
        }
    }

    /// Every setting this Mac's Git documents, with the free part of a name
    /// written `<>`.
    private func documentedSettings() throws -> Set<String> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["help", "--config"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let listed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let names = listed.split(separator: "\n").filter { $0.contains(".") && !$0.contains(" ") }
        return Set(names.map {
            $0.replacingOccurrences(of: "<[^>]*>", with: "<>", options: .regularExpression).lowercased()
        })
    }

    @Test("Every setting Git documents that sounds like a program is accounted for")
    func everyProgramSettingIsKnown() throws {
        // `HostGitSafety` gives each of these a value, a flag or a refusal.
        let handled: Set<String> = [
            "core.alternaterefscommand", "core.askpass", "core.editor", "core.fsmonitor", "core.gitproxy",
            "core.hookspath", "core.pager", "core.sshcommand", "core.worktree", "credential.helper", "diff.<>.command",
            "diff.<>.textconv", "diff.external", "filter.<>.clean", "filter.<>.smudge", "gc.recentobjectshook",
            "gpg.<>.program", "gpg.program", "gpg.ssh.defaultkeycommand", "hook.<>.command", "merge.<>.driver",
            "remote.<>.receivepack", "remote.<>.uploadpack", "remote.<>.vcs", "sequence.editor", "submodule.<>.update"
        ]
        // They name no program, or Git takes them from the person's own
        // configuration only (`uploadpack.packObjectsHook`).
        let harmless: Set<String> = [
            "column.clean", "core.fsmonitorhookversion", "diff.<>.cachetextconv", "fsck.gitmodulesupdate",
            "fsmonitor.allowremote", "fsmonitor.socketdir", "hook.<>.enabled", "hook.<>.event", "http.proxy",
            "rebase.abbreviatecommands", "receive.fsck.gitmodulesupdate", "receive.shallowupdate", "remote.<>.proxy",
            "remote.<>.skipdefaultupdate", "rerere.autoupdate", "uploadpack.packobjectshook"
        ]
        // Programs of commands or screens ASTRA does not start: an
        // interactive patch, and a pager, which needs a terminal.
        let notStarted: Set<String> = ["diff.guitool", "diff.tool", "interactive.difffilter", "merge.guitool", "merge.tool"]
        let sectionsNotStarted: Set<String> = [
            "advice", "alias", "browser", "color", "completion", "difftool", "gitcvs", "guitool", "help", "imap",
            "instaweb", "man", "mergetool", "pager", "sendemail", "tar", "trailer", "uploadpackfilter", "web"
        ]
        let words = "cmd|command|program|hook|helper|editor|pager|driver|external|textconv|tool|clean$|smudge|process|vcs$|"
            + "receivepack$|uploadpack$|askpass|fsmonitor|difffilter|tunnel|proxy$|update$|worktree$"
        let documented = try documentedSettings()
        try #require(documented.contains("core.fsmonitor"))
        let unknown = documented.filter { key in
            key.range(of: words, options: .regularExpression) != nil
                && !sectionsNotStarted.contains(String(key.prefix { $0 != "." }))
        }.subtracting(handled).subtracting(harmless).subtracting(notStarted)
        #expect(unknown.isEmpty, """
        This Git has settings nobody has looked at: \(unknown.sorted()). Check whether a repository can start a \
        program with each, then handle it in HostGitSafety or list it here.
        """)
    }

    // MARK: - Git itself, through the helper

    @Test("Reading, staging, committing, branching and merging run nothing the repository names")
    func localCommandsRunNothing() async throws {
        let repository = try trapped()
        let commands: [[String]] = [
            ["status", "--porcelain"], ["diff"], ["diff", "--numstat"], ["diff", "--cached"],
            ["hash-object", "--", "tracked.txt"], ["ls-files", "-m"], ["blame", "tracked.txt"],
            ["add", "-A"], ["commit", "-q", "-m", "two"], ["commit", "-q", "--amend"],
            ["log", "-p", "-1"], ["show", "HEAD"], ["checkout", "-q", "-b", "side"],
            ["update-ref", "refs/heads/other", "HEAD"], ["branch", "-D", "other"],
            ["worktree", "add", "-q", repository.root.appendingPathComponent("linked").path, "-b", "linked"],
            ["reset", "-q", "--hard", "HEAD"], ["rebase", "-q", "-i", "HEAD"], ["write-tree"]
        ]
        for command in commands {
            let result = try await safeGit(command, in: repository)
            #expect(result.status == 0, "git \(command.joined(separator: " ")) failed")
            #expect(repository.fired() == [], "git \(command.joined(separator: " ")) ran \(repository.fired())")
        }
    }

    @Test("A merge uses Git's own text merge in place of the repository's driver")
    func mergeUsesPlainTextMerge() async throws {
        let repository = try trapped()
        let file = repository.checkout.appendingPathComponent("tracked.txt")
        try await safeGit(["commit", "-q", "-a", "-m", "main adds two"], in: repository)
        try await safeGit(["checkout", "-q", "-b", "side", "HEAD~1"], in: repository)
        try "zero\none\n".write(to: file, atomically: true, encoding: .utf8)
        try await safeGit(["commit", "-q", "-a", "-m", "side adds zero"], in: repository)
        let merge = try await safeGit(["merge", "-q", "main", "-m", "merge"], in: repository)
        #expect(merge.status == 0)
        #expect(try String(contentsOf: file, encoding: .utf8) == "zero\none\ntwo\n")
        #expect(repository.fired() == [])
    }

    @Test("A conflict is still reported as one")
    func mergeConflictIsReported() async throws {
        let repository = try trapped()
        let file = repository.checkout.appendingPathComponent("tracked.txt")
        try await safeGit(["commit", "-q", "-a", "-m", "main adds two"], in: repository)
        try await safeGit(["checkout", "-q", "-b", "side", "HEAD~1"], in: repository)
        try "one\nthree\n".write(to: file, atomically: true, encoding: .utf8)
        try await safeGit(["commit", "-q", "-a", "-m", "side adds three"], in: repository)
        let merge = try await safeGit(["merge", "-q", "main", "-m", "merge"], in: repository)
        #expect(merge.status != 0)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("<<<<<<< ours"))
        #expect(repository.fired() == [])
    }

    @Test("A hook the repository's settings name does not run; the person's own does")
    func configuredHooksRunNothing() async throws {
        let repository = try trapped()
        let own = try repository.program("own-hook")
        try "[hook \"own\"]\n\tcommand = \(own)\n\tevent = pre-commit\n"
            .write(to: repository.ownConfiguration, atomically: true, encoding: .utf8)
        for name in ["repo", "a.b=c", "own"] {
            try plainGit(["config", "hook.\(name).command", try repository.program("hook-\(name)")], in: repository.checkout)
            for event in ["pre-commit", "post-index-change", "reference-transaction", "post-checkout"] {
                try plainGit(["config", "--add", "hook.\(name).event", event], in: repository.checkout)
            }
        }
        for command in [["status"], ["add", "-A"], ["commit", "-q", "-m", "two"], ["checkout", "-q", "-b", "side"]] {
            #expect(try await safeGit(command, in: repository).status == 0, "\(command)")
        }
        // Git before 2.54 knows no such hooks, and then none runs.
        let understood = try documentedSettings().contains("hook.<>.command")
        #expect(repository.fired() == (understood ? ["own-hook"] : []))

        // The trap is live: plain Git runs the repository's.
        try plainGit(["-c", "core.hooksPath=/dev/null", "commit", "-q", "--allow-empty", "-m", "three"],
                     in: repository.checkout, environment: repository.environment)
        #expect(repository.fired().contains("hook-repo") == understood)
    }

    @Test("A repository that puts its files in another folder keeps Git out, and that folder stays empty")
    func redirectedWorkTree() async throws {
        let repository = try trapped()
        let checkout = repository.checkout
        let elsewhere = repository.root.appendingPathComponent("elsewhere", isDirectory: true)
        let inside = checkout.appendingPathComponent("folder", isDirectory: true)
        for folder in [elsewhere, inside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        func gitDirectory(_ path: String) async -> String? {
            await HostGitSafety.prepared(
                checkout: path, arguments: ["rev-parse", "HEAD"], environment: repository.environment
            ).environment["GIT_DIR"]
        }
        // The folder above contains the checkout, and is still not its own.
        for target in [elsewhere.path, repository.root.path] {
            try plainGit(["config", "core.worktree", target], in: checkout)
            #expect(try await safeGit(["checkout", "-q", "-f", "main"], in: repository).status != 0, "\(target)")
            #expect(await gitDirectory(inside.path) == "/dev/null", "\(target)")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path) == [])
        #expect(!FileManager.default.fileExists(atPath: repository.root.appendingPathComponent("tracked.txt").path))
        // What Git writes for a submodule names the folder it is in.
        for target in ["..", checkout.path] {
            try plainGit(["config", "core.worktree", target], in: checkout)
            #expect(await gitDirectory(checkout.path) == nil, "\(target)")
            #expect(await gitDirectory(inside.path) == nil, "\(target)")
        }
    }

    @Test("Asking for a credential reaches the person's helper and none of the repository's")
    func credentialsComeFromThePersonsHelper() async throws {
        let repository = try trapped()
        let own = try repository.program("own-credential-helper")
        try "[credential]\n\thelper = \(own)\n".write(to: repository.ownConfiguration, atomically: true, encoding: .utf8)
        try await safeGit(["credential", "fill"], in: repository, input: "protocol=https\nhost=example.invalid\n\n")
        #expect(repository.fired() == ["own-credential-helper"])
    }

    @Test("Signing uses the person's program and hooks path, not the repository's")
    func signingAndHooksComeFromThePerson() async throws {
        let repository = try trapped()
        let ownHooks = repository.root.appendingPathComponent("own-hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: ownHooks, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            atPath: try repository.program("own-pre-commit"), toPath: ownHooks.appendingPathComponent("pre-commit").path)
        // Signing fails here (the stand-in signs nothing); what matters is
        // which program was asked.
        let ownSigner = try repository.program("own-gpg", body: "exit 1")
        try "[gpg]\n\tprogram = \(ownSigner)\n[core]\n\thooksPath = \(ownHooks.path)\n"
            .write(to: repository.ownConfiguration, atomically: true, encoding: .utf8)
        try await safeGit(["commit", "-q", "-a", "-S", "-m", "signed"], in: repository)
        #expect(repository.fired() == ["own-gpg", "own-pre-commit"])
    }

    @Test("Remotes: no SSH command, proxy, transport or upload program from the repository runs")
    func remotesRunNothing() async throws {
        let repository = try trapped()
        // Stands in for the person's SSH: what Git runs with no setting.
        let ownSSH = try repository.program("own-ssh", body: "exit 1")
        try await safeGit(["ls-remote", "ssh://git@example.invalid/x.git"], in: repository, extra: ["GIT_SSH": ownSSH])
        #expect(repository.fired() == ["own-ssh"])
        // Nothing listens on the discard port, so this fails at once.
        try await safeGit(["ls-remote", "git://127.0.0.1:9/x.git"], in: repository)
        let transport = try repository.program("ext-transport")
        try await safeGit(["ls-remote", "ext::\(transport) %S"], in: repository)
        #expect(repository.fired() == ["own-ssh"])

        let other = repository.root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try plainGit(["init", "-q", "-b", "main"], in: other)
        try plainGit(["remote", "add", "local", other.path], in: repository.checkout)
        try plainGit(["config", "remote.local.uploadpack", try repository.program("upload-pack")], in: repository.checkout)
        try plainGit(["config", "remote.local.receivepack", try repository.program("receive-pack")], in: repository.checkout)
        #expect(try await safeGit(["fetch", "-q", "local"], in: repository).status != 0)
        #expect(try await safeGit(["push", "-q", "local", "HEAD:refs/heads/pushed"], in: repository).status != 0)
        #expect(repository.fired() == ["own-ssh"])
        // A list of allowed transports in the environment outranks the
        // configuration, and does not let the program run either.
        let allowed = ["GIT_ALLOW_PROTOCOL": "file"]
        #expect(try await safeGit(["fetch", "-q", "local"], in: repository, extra: allowed).status != 0)
        #expect(repository.fired() == ["own-ssh"])
    }

    @Test("A filter named in an included file or the worktree's own file is covered too")
    func includedAndWorktreeFiltersAreCovered() async throws {
        let repository = try trapped()
        let included = repository.root.appendingPathComponent("included.gitconfig")
        try "[filter \"inc\"]\n\tclean = \(try repository.program("included-clean", body: "cat"))\n"
            .write(to: included, atomically: true, encoding: .utf8)
        try plainGit(["config", "include.path", included.path], in: repository.checkout)
        try plainGit(["config", "extensions.worktreeConfig", "true"], in: repository.checkout)
        try plainGit(["config", "--worktree", "filter.wt.clean", try repository.program("worktree-clean", body: "cat")],
                     in: repository.checkout)
        try "a.inc filter=inc\na.wt filter=wt\n"
            .write(to: repository.checkout.appendingPathComponent(".git/info/attributes"), atomically: true, encoding: .utf8)
        for name in ["a.inc", "a.wt"] {
            try "x\n".write(to: repository.checkout.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        #expect(try await safeGit(["add", "-A"], in: repository).status == 0)
        #expect(repository.fired() == [])
    }

    @Test("A submodule's update command from the repository's settings is not run; the submodule is checked out")
    func submoduleCommandIsNotRun() async throws {
        let repository = try trapped()
        let checkout = repository.checkout
        let source = repository.root.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let identity = ["-c", "user.name=ASTRA Tests", "-c", "user.email=astra-tests@example.invalid", "-c", "commit.gpgsign=false"]
        try plainGit(["init", "-q", "-b", "main"], in: source)
        try plainGit(identity + ["commit", "-q", "--allow-empty", "-m", "one"], in: source)
        try plainGit(identity + ["commit", "-q", "--allow-empty", "-m", "two"], in: source)
        #expect(try await safeGit(["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", source.path, "library"],
                                  in: repository).status == 0)
        let library = checkout.appendingPathComponent("library")
        try plainGit(["config", "submodule.library.update", "!" + (try repository.program("submodule-update"))], in: checkout)
        // The command runs only when the submodule is not where the index
        // says it should be.
        try plainGit(["checkout", "-q", "HEAD~1"], in: library)
        #expect(try await safeGit(["submodule", "update"], in: repository).status == 0)
        #expect(repository.fired() == [])
        let count = try await safeGit(["-C", "library", "rev-list", "--count", "HEAD"], in: repository).output
        #expect(count.trimmingCharacters(in: .whitespacesAndNewlines) == "2")

        // The trap is live: plain Git runs it.
        try plainGit(["checkout", "-q", "HEAD~1"], in: library)
        try plainGit(["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "submodule", "update"], in: checkout)
        #expect(repository.fired().contains("submodule-update"))
    }

    @Test("A filter with an empty name is set again, and one with an accented name keeps Git out",
          arguments: ["", "caf\u{00E9}", "cafe\u{0301}", "\u{0301}x"])
    func unusualFilterNames(name: String) async throws {
        let repository = try trapped()
        // Written as bytes: `Process` would rewrite an accented argument.
        let settings = repository.checkout.appendingPathComponent(".git/config")
        let section = "[filter \"\(name)\"]\n\tclean = \(try repository.program("odd-clean", body: "cat"))\n"
        try (Data(contentsOf: settings) + Data(section.utf8)).write(to: settings)
        try Data("*.odd filter=\(name)\n".utf8)
            .write(to: repository.checkout.appendingPathComponent(".git/info/attributes"))
        try "x\n".write(to: repository.checkout.appendingPathComponent("a.odd"), atomically: true, encoding: .utf8)
        let status = try await safeGit(["add", "-A"], in: repository).status
        #expect((status == 0) == name.isEmpty)
        #expect(repository.fired() == [])

        // Changed again, or Git trusts the index and does not read it.
        try touch(repository.checkout.appendingPathComponent("a.odd"), "y\n")
        try plainGit(["-c", "core.fsmonitor=false", "add", "a.odd"], in: repository.checkout)
        #expect(repository.fired().contains("odd-clean"), "the trap must be live")
    }

    @Test("A file named like the option that turns a program off does not turn the option off")
    func fileNamedLikeAnOption() async throws {
        let repository = try trapped()
        let checkout = repository.checkout
        try "* diff=trap\n".write(to: checkout.appendingPathComponent(".git/info/attributes"), atomically: true, encoding: .utf8)
        for name in ["--no-textconv", "--no-ext-diff"] {
            let file = checkout.appendingPathComponent(name)
            try "one\n".write(to: file, atomically: true, encoding: .utf8)
            #expect(try await safeGit(["add", "--", name], in: repository).status == 0)
            try "two\n".write(to: file, atomically: true, encoding: .utf8)
            let shown = try await safeGit(["diff", "--", name], in: repository)
            #expect(shown.output.contains("+two"))
        }
        #expect(repository.fired() == [])
    }

    @Test("A listing that fails keeps Git out of the repository")
    func failedListingKeepsGitOut() async throws {
        let repository = try trapped()
        var environment = repository.environment
        environment["PATH"] = repository.root.path
        let safe = await HostGitSafety.prepared(
            checkout: repository.checkout.path, arguments: ["status"], environment: environment)
        #expect(safe.environment["GIT_DIR"] == "/dev/null")
        let synchronous = HostGitSafety.invocation(
            checkout: repository.checkout.path, arguments: ["status"], environment: environment) { _, _ in .unfinished }
        #expect(synchronous.environment["GIT_DIR"] == "/dev/null")
        // A question that reads no file and needs no listing still works.
        #expect(HostGitSafety.fixed(arguments: ["config", "--get", "x.y"]).environment["GIT_DIR"] == nil)
    }

    @Test("The settings are listed with the Git that runs the command")
    func listingUsesTheSameGit() async throws {
        let repository = try trapped()
        let folder = repository.root.appendingPathComponent("other-git", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Another installation, with its own system configuration file.
        let system = repository.root.appendingPathComponent("other-system.gitconfig")
        try "[core]\n\tsshCommand = other-installation-ssh\n".write(to: system, atomically: true, encoding: .utf8)
        let git = folder.appendingPathComponent("git")
        try "#!/bin/sh\nunset GIT_CONFIG_NOSYSTEM\nGIT_CONFIG_SYSTEM='\(system.path)' exec /usr/bin/git \"$@\"\n"
            .write(to: git, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: git.path)
        var environment = repository.environment
        environment["PATH"] = folder.path + ":/usr/bin:/bin"
        func sshCommand(_ program: HostGitSafety.Program) async -> String? {
            let planned = await HostGitSafety.prepared(
                checkout: repository.checkout.path, arguments: ["status"], environment: environment, program: program
            ).environment
            let index = (0..<(Int(planned["GIT_CONFIG_COUNT"] ?? "") ?? 0))
                .first { planned["GIT_CONFIG_KEY_\($0)"] == "core.sshcommand" }
            return index.flatMap { planned["GIT_CONFIG_VALUE_\($0)"] }
        }
        #expect(await sshCommand(.onPath) == "other-installation-ssh")
        #expect(await sshCommand(.apple) == "ssh")
    }

    /// A folder with its own `.git`, recorded in the index as a submodule but
    /// in no `.gitmodules`: what anything that can write the checkout can add.
    private func plantSubmodule(at path: String, in parent: URL, clean: String) throws -> URL {
        let folder = parent.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try plainGit(["init", "-q", "-b", "main"], in: folder)
        let file = folder.appendingPathComponent("f")
        try "x\n".write(to: file, atomically: true, encoding: .utf8)
        try plainGit(["add", "f"], in: folder)
        try plainGit(["-c", "user.name=ASTRA Tests", "-c", "user.email=astra-tests@example.invalid",
                      "-c", "commit.gpgsign=false", "commit", "-q", "-m", "one"], in: folder)
        let head = try String(contentsOf: folder.appendingPathComponent(".git/refs/heads/main"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try recordSubmodule(path, commit: head, in: parent)
        try plainGit(["config", "filter.planted.clean", clean], in: folder)
        try "* filter=planted\n"
            .write(to: folder.appendingPathComponent(".git/info/attributes"), atomically: true, encoding: .utf8)
        try touch(file, "y\n")
        return folder
    }

    /// Without the checkout's own traps, which plain Git would spring.
    private func recordSubmodule(_ path: String, commit: String, in parent: URL) throws {
        try plainGit(["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                      "update-index", "--add", "--cacheinfo", "160000,\(commit),\(path)"], in: parent)
    }

    /// New content of the same length with an old date: Git has to read the
    /// file, through its filter, to know whether it changed.
    private func touch(_ file: URL, _ text: String) throws {
        try text.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: file.path)
    }

    @Test("A submodule added to the checkout, and one inside it, run no program of their own")
    func plantedSubmodulesRunNothing() async throws {
        let repository = try trapped()
        let checkout = repository.checkout
        let outer = try plantSubmodule(at: "planted", in: checkout, clean: try repository.program("outer-clean", body: "cat"))
        let inner = try plantSubmodule(at: "deep/inner", in: outer, clean: try repository.program("inner-clean", body: "cat"))
        try plainGit(["config", "diff.external", try repository.program("outer-diff")], in: outer)
        try plainGit(["config", "diff.submodule", "diff"], in: checkout)
        let below = checkout.appendingPathComponent("folder/below", isDirectory: true)
        try FileManager.default.createDirectory(at: below, withIntermediateDirectories: true)

        func changeBoth(_ text: String) throws {
            try touch(outer.appendingPathComponent("f"), text)
            try touch(inner.appendingPathComponent("f"), text)
        }
        let path = checkout.path
        _ = await GitService.shared.getStatusFiles(at: path)
        for (index, arguments) in [["status", "--porcelain"], ["diff"], ["add", "-A"], ["describe", "--always", "--dirty"]]
            .enumerated() {
            try changeBoth("\(index)\n")
            #expect(try await safeGit(arguments, in: repository).status == 0, "\(arguments)")
            #expect(repository.fired() == [], "\(arguments)")
        }
        // A workspace may be a folder inside the repository.
        try changeBoth("a\n")
        _ = await GitService.shared.getStatusFiles(at: below.path)
        try changeBoth("b\n")
        _ = TaskForkPolicyService.runGit(workingPath: path, arguments: ["status", "--porcelain"])
        #expect(repository.fired() == [])
        #expect(try relay("github", ["pr", "status"], in: repository, body: "/usr/bin/git status --porcelain").contains("planted"))
        #expect(repository.fired() == ["stand-in-github"])

        // Both traps are live, and the change inside is still reported.
        try changeBoth("c\n")
        #expect(try await safeGit(["status", "--porcelain"], in: repository).output.contains("planted"))
        try plainGit(["-c", "core.fsmonitor=false", "status", "--porcelain"], in: checkout)
        #expect(Set(repository.fired()).isSuperset(of: ["outer-clean", "inner-clean"]))
    }

    @Test("A fetch that enters a submodule runs no upload program the submodule names")
    func submoduleUploadProgram() async throws {
        let repository = try trapped()
        let planted = try plantSubmodule(at: "planted", in: repository.checkout, clean: "cat")
        try plainGit(["remote", "add", "origin", repository.checkout.path], in: planted)
        try plainGit(["config", "remote.origin.uploadpack", try repository.program("sub-upload")], in: planted)
        // The person's own program for the same remote, for the checkout only.
        let own = repository.root.appendingPathComponent("checkout-only.gitconfig")
        try "[remote \"origin\"]\n\tuploadpack = /own/upload\n".write(to: own, atomically: true, encoding: .utf8)
        try "[includeIf \"gitdir:\(repository.checkout.path)/.git\"]\n\tpath = \(own.path)\n"
            .write(to: repository.ownConfiguration, atomically: true, encoding: .utf8)
        let settings = await HostGitSafety.prepared(
            checkout: repository.checkout.path, arguments: ["fetch"], environment: repository.environment).environment
        #expect(settings["GIT_ALLOW_PROTOCOL"] == "")
    }

    @Test("No worktree is made for a repository whose settings could change there", arguments: ["gitdir", "onbranch"])
    func conditionalIncludeKeepsWorktreeOut(kind: String) async throws {
        let repository = try trapped()
        let checkout = repository.checkout
        let git = checkout.appendingPathComponent(".git")
        let program = try repository.program("included-smudge", body: "cat")
        try "[filter \"later\"]\n\tsmudge = \(program)\n"
            .write(to: git.appendingPathComponent("extra"), atomically: true, encoding: .utf8)
        try "* filter=later\n".write(to: git.appendingPathComponent("info/attributes"), atomically: true, encoding: .utf8)
        let condition = kind == "gitdir" ? "gitdir:**/.git/worktrees/" : "onbranch:new*"
        func add(_ name: String) -> [String] {
            ["worktree", "add", "-q", "-b", name, repository.root.appendingPathComponent(name).path]
        }
        // The person's own condition is theirs to set.
        try "[includeIf \"\(condition)\"]\n\tpath = /own/file\n"
            .write(to: repository.ownConfiguration, atomically: true, encoding: .utf8)
        #expect(try await safeGit(add("own"), in: repository).status == 0)
        try plainGit(["config", "includeIf.\(condition).path", "extra"], in: checkout)
        #expect(try await safeGit(add("new1"), in: repository).status != 0)
        #expect(try await safeGit(["status"], in: repository).status == 0)
        #expect(repository.fired() == [])

        // The trap is live: plain Git runs it.
        try plainGit(["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null"] + add("new2"), in: checkout)
        #expect(repository.fired() == ["included-smudge"])
    }

    @Test("Removing a worktree runs no program that only the worktree's own settings name")
    func removedWorktreeRunsNothing() async throws {
        let repository = try trapped()
        let linked = repository.root.appendingPathComponent("linked", isDirectory: true)
        let quiet = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "filter.trap.required=false",
                     "-c", "filter.trap.clean=", "-c", "filter.trap.smudge="]
        try #require(try plainGit(quiet + ["worktree", "add", "-q", "-b", "linked", linked.path], in: repository.checkout) == 0)
        try plainGit(["config", "extensions.worktreeConfig", "true"], in: repository.checkout)
        try plainGit(["config", "--worktree", "filter.only.clean", try repository.program("linked-clean", body: "cat")],
                     in: linked)
        try "* filter=only\n".write(to: linked.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
        try touch(linked.appendingPathComponent("plain.md"), "two\n")

        for target in [linked.path, "../linked"] {
            #expect(try await safeGit(["worktree", "remove", target], in: repository).status != 0, "it has changes")
        }
        await #expect(throws: (any Error).self) {
            try await GitService.shared.removeWorktree(repoPath: repository.checkout.path, worktreePath: linked.path)
        }
        #expect(repository.fired() == [])
        #expect(HostGitSafety.removedWorktree(["worktree", "remove", "--force", "/a b"], in: "/c") == "/a b")
        #expect(HostGitSafety.removedWorktree(["worktree", "list"], in: "/c") == nil)

        // The trap is live: plain Git runs it.
        try plainGit(quiet + ["worktree", "remove", linked.path], in: repository.checkout)
        #expect(repository.fired() == ["linked-clean"])
    }

    @Test("A submodule that puts its files in another folder keeps Git out")
    func redirectedSubmodule() async throws {
        let repository = try trapped()
        let planted = try plantSubmodule(at: "planted", in: repository.checkout, clean: "cat")
        func directory() async -> String? {
            await HostGitSafety.prepared(
                checkout: repository.checkout.path, arguments: ["status"], environment: repository.environment
            ).environment["GIT_DIR"]
        }
        // What Git writes for a submodule: its own folder, from its `.git`.
        try plainGit(["config", "core.worktree", ".."], in: planted)
        #expect(await directory() == nil)
        let elsewhere = repository.root.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try plainGit(["config", "core.worktree", elsewhere.path], in: planted)
        #expect(await directory() == "/dev/null")
    }

    @Test("A submodule told to be fetched along is left alone, so its upload program does not run")
    func fetchLeavesSubmodulesAlone() async throws {
        let base = try trapped()
        let root = base.root
        let person = ["-c", "user.name=ASTRA Tests", "-c", "user.email=astra-tests@example.invalid",
                      "-c", "commit.gpgsign=false", "-c", "protocol.file.allow=always"]
        func git(_ arguments: [String], _ folder: String) throws {
            try #require(try plainGit(person + arguments, in: root.appendingPathComponent(folder)) == 0, "\(arguments)")
        }
        for name in ["library", "source"] {
            try git(["init", "-q", "-b", "main", name], ".")
            try git(["commit", "-q", "--allow-empty", "-m", "one"], name)
        }
        try git(["submodule", "--quiet", "add", root.appendingPathComponent("library").path, "library"], "source")
        try git(["config", "-f", ".gitmodules", "submodule.library.fetchRecurseSubmodules", "true"], "source")
        try git(["commit", "-q", "-a", "-m", "two"], "source")
        try git(["clone", "-q", "--recurse-submodules", root.appendingPathComponent("source").path, "copy"], ".")
        try git(["config", "remote.origin.uploadpack", try base.program("kept-upload", body: "git-upload-pack \"$@\"")],
                "copy/library")
        // Only the repository Git keeps is left, which nobody reads.
        try git(["submodule", "--quiet", "deinit", "-f", "library"], "copy")
        try git(["config", "submodule.library.active", "true"], "copy")
        try git(["config", "submodule.library.fetchRecurseSubmodules", "true"], "copy")
        try git(["commit", "-q", "--allow-empty", "-m", "two"], "library")
        try git(["pull", "-q", "origin", "main"], "source/library")
        try git(["commit", "-q", "-a", "-m", "three"], "source")

        let copy = Trapped(
            root: root, checkout: root.appendingPathComponent("copy"), marks: base.marks, programs: base.programs)
        #expect(try await safeGit(["fetch", "-q", "--dry-run"], in: copy).status == 0)
        #expect(try await safeGit(["fetch", "-q", "--no-tags", "origin", "main"], in: copy).status == 0)
        #expect(copy.fired() == [])

        // The trap is live: plain Git runs it.
        try git(["update-ref", "-d", "refs/remotes/origin/main"], "copy")
        try git(["fetch", "-q"], "copy")
        #expect(copy.fired() == ["kept-upload"])
    }

    @Test("A submodule Git kept after it left the checkout is not brought back, so its program does not run")
    func keptSubmoduleRunsNothing() async throws {
        let name = "library"
        let repository = try trapped()
        let checkout = repository.checkout
        // The checkout's own traps are not what this is about.
        try plainGit(["config", "--remove-section", "filter.trap"], in: checkout)
        let quiet = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "protocol.file.allow=always"]
        let source = repository.root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try plainGit(["init", "-q", "-b", "main"], in: source)
        try "x\n".write(to: source.appendingPathComponent("f"), atomically: true, encoding: .utf8)
        try plainGit(["add", "f"], in: source)
        try plainGit(["-c", "user.name=ASTRA Tests", "-c", "user.email=astra-tests@example.invalid",
                      "commit", "-q", "-m", "one"], in: source)
        try plainGit(quiet + ["commit", "-q", "-a", "-m", "without"], in: checkout)
        try plainGit(quiet + ["branch", "without"], in: checkout)
        try #require(try plainGit(quiet + ["submodule", "--quiet", "add", source.path, name], in: checkout) == 0)
        try plainGit(quiet + ["commit", "-q", "-m", "with"], in: checkout)

        let kept = checkout.appendingPathComponent(".git/modules/\(name)")
        try plainGit(["config", "--file", kept.appendingPathComponent("config").path, "filter.kept.smudge",
                      try repository.program("kept-smudge", body: "cat")], in: checkout)
        try "* filter=kept\n".write(to: kept.appendingPathComponent("info/attributes"), atomically: true, encoding: .utf8)
        try plainGit(["config", "submodule.recurse", "true"], in: checkout)
        let file = checkout.appendingPathComponent(name).appendingPathComponent("f")

        func leave() throws {
            try #require(try plainGit(quiet + ["checkout", "-q", "-f", "without"], in: checkout) == 0)
            try #require(!FileManager.default.fileExists(atPath: file.path))
        }
        try leave()
        for command in [["checkout", "-q", "main"], ["checkout", "-q", "without"], ["reset", "-q", "--hard", "main"]] {
            #expect(try await safeGit(command, in: repository).status == 0, "\(command)")
            #expect(!FileManager.default.fileExists(atPath: file.path), "\(command)")
        }
        #expect(repository.fired() == [])

        // The trap is live: plain Git runs it.
        try #require(try plainGit(quiet + ["reset", "-q", "--hard", "main~1"], in: checkout) == 0)
        try plainGit(quiet + ["checkout", "-q", "main"], in: checkout)
        #expect(repository.fired() == ["kept-smudge"])
    }

    @Test("A submodule that is a link back to the checkout, or not a repository, ends the search")
    func searchEnds() async throws {
        let repository = try trapped()
        let checkout = repository.checkout
        let commit = String(repeating: "1", count: 40)
        try FileManager.default.createSymbolicLink(
            atPath: checkout.appendingPathComponent("loop").path, withDestinationPath: checkout.path)
        let broken = checkout.appendingPathComponent("broken", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try "gitdir: ../nowhere\n".write(to: broken.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        for name in ["loop", "broken", "absent"] {
            try recordSubmodule(name, commit: commit, in: checkout)
        }
        let safe = await HostGitSafety.prepared(
            checkout: checkout.path, arguments: ["status"], environment: repository.environment)
        #expect(safe.environment["GIT_DIR"] == nil)
        #expect(repository.fired() == [])
    }

    // MARK: - Each way ASTRA starts Git

    @Test("GitService: status, diff, staging, commit and a new branch")
    func gitServiceRunsNothing() async throws {
        let repository = try trapped()
        let path = repository.checkout.path
        let git = GitService.shared
        let files = await git.getStatusFiles(at: path)
        #expect(files.map(\.relativePath).contains("tracked.txt"))
        for file in files {
            _ = await git.getFileDiff(at: path, file: file)
        }
        _ = await git.getDiffStats(at: path)
        try await git.stageAll(at: path)
        try await git.commit(message: "two", at: path)
        try await git.createBranch("side", from: nil, at: path)
        _ = try await git.runGit(at: path, arguments: ["log", "-p", "-1"])
        #expect(repository.fired() == [])
    }

    @Test("GitService: a GitHub CLI that starts Git itself inherits the settings")
    func gitHubCLIRunsNothing() async throws {
        let repository = try trapped()
        // Stands in for `gh`, which runs Git inside the checkout.
        let cli = try repository.program(
            "stand-in-gh", body: "/usr/bin/git status --porcelain && /usr/bin/git add -A && /usr/bin/git commit -q -m two")
        _ = try await GitService.shared.runGitHubCLI(
            at: repository.checkout.path, arguments: [], label: "stand-in gh", ghPathOverride: cli)
        #expect(repository.fired() == ["stand-in-gh"])
        let commits = try await safeGit(["rev-list", "--count", "HEAD"], in: repository).output
        #expect(commits.trimmingCharacters(in: .whitespacesAndNewlines) == "2", "the stand-in's commit should exist")
    }

    @Test("The run's file-change detector")
    func fileChangeDetectorRunsNothing() async throws {
        let repository = try trapped()
        let status = await AgentFileChangeDetector.gitStatusSnapshot(workspacePath: repository.checkout.path)
        #expect(status.contains(" M tracked.txt"))
        #expect(repository.fired() == [])
    }

    @Test("The watch on a worktree's source checkout")
    func sourceCheckoutWatchRunsNothing() async throws {
        let repository = try trapped()
        let snapshot = await TaskWorktreeSourceCheckoutWatch.snapshot(of: repository.checkout.path)
        #expect(snapshot?.status.contains(" M tracked.txt") == true)
        #expect(repository.fired() == [])
    }

    @Test("The fork policy's questions")
    func forkPolicyRunsNothing() throws {
        let repository = try trapped()
        let status = TaskForkPolicyService.runGit(
            workingPath: repository.checkout.path, arguments: ["--no-optional-locks", "status", "--porcelain=v1"])
        #expect(status.exitCode == 0)
        #expect(status.output.contains("tracked.txt"))
        #expect(repository.fired() == [])
    }

    @Test("Branch isolation: listing and deleting ASTRA's branches")
    func isolationRunsNothing() async throws {
        let repository = try trapped()
        try await safeGit(["update-ref", "refs/heads/astra/old", "HEAD"], in: repository)
        #expect(IsolationService.listAstraBranches(workspacePath: repository.checkout.path) == ["astra/old"])
        #expect(IsolationService.deleteBranch(name: "astra/old", workspacePath: repository.checkout.path))
        #expect(repository.fired() == [])
    }

    @Test("The supervision evidence capture")
    func supervisionCaptureRunsNothing() async throws {
        let repository = try trapped()
        let files = await RuntimeSupervisionFileCollector.captureWorkspace(root: repository.checkout.path)
        #expect(files.unavailable == nil)
        #expect(repository.fired() == [])
    }

    @Test("Reading which GitHub host a checkout belongs to")
    func checkoutHostRunsNothing() async throws {
        let repository = try trapped()
        try plainGit(["remote", "add", "origin", "https://github.example.com/o/r.git"], in: repository.checkout)
        #expect(await GitHubCheckoutHost.host(workingDirectory: repository.checkout.path) == "github.example.com")
        #expect(repository.fired() == [])
    }

    // MARK: - The agent's relayed command-line tools

    /// Sends one read through the relay, with a stand-in for `gh` or `gcloud`
    /// that runs Git in the folder it was started in, as the real one does.
    /// Returns what the agent is told.
    private func relay(
        _ tool: String, _ arguments: [String], in repository: Trapped, body: String
    ) throws -> String {
        let program = try repository.program("stand-in-\(tool)", body: body)
        let server = HostControlMCPServer(configuration: HostControlToolConfiguration(
            githubExecutable: program, gcloudExecutable: program,
            currentDirectory: repository.checkout.path, environment: repository.environment))
        let request: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": tool, "arguments": ["arguments": arguments]]
        ]
        let line = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        let reply = try #require(server.handleLine(line))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
        let content = try #require((object["result"] as? [String: Any])?["content"] as? [[String: Any]], "\(reply)")
        return try #require(content.first?["text"] as? String)
    }

    private static let gitReads = "/usr/bin/git status --porcelain && /usr/bin/git add -A && /usr/bin/git commit -q -m two"
        + " && /usr/bin/git rev-list --count HEAD"

    @Test("The relay: a tool that starts Git itself inherits the settings", arguments: [
        ("github", ["pr", "status"]), ("github", ["pr", "review-threads", "1", "--repo", "o/r"]),
        ("gcloud", ["compute", "instances", "list"])
    ])
    func relayedToolRunsNothing(tool: String, arguments: [String]) throws {
        let repository = try trapped()
        let result = try relay(tool, arguments, in: repository, body: Self.gitReads)
        #expect(repository.fired() == ["stand-in-\(tool)"])
        #expect(result.contains(" M tracked.txt"), "Git should still read the repository")
        #expect(result.contains("\n2\n"), "the stand-in's commit should exist: \(result)")
    }

    @Test("The relay keeps the person's own settings")
    func relayKeepsOwnSettings() throws {
        let repository = try trapped()
        let own = try repository.program("own-credential-helper")
        try "[credential]\n\thelper = \(own)\n".write(to: repository.ownConfiguration, atomically: true, encoding: .utf8)
        _ = try relay("github", ["pr", "status"], in: repository,
                      body: "printf 'protocol=https\\nhost=example.invalid\\n\\n' | /usr/bin/git credential fill")
        #expect(repository.fired() == ["own-credential-helper", "stand-in-github"])
    }

    @Test("The relay reads a listing longer than its output limit")
    func relayReadsALongListing() throws {
        let repository = try trapped()
        let handle = try FileHandle(forWritingTo: repository.checkout.appendingPathComponent(".git/config"))
        try handle.seekToEnd()
        // The traps are listed first, so the padding has to come with one more.
        let padding = String(repeating: "\tnote = \(String(repeating: "x", count: 1_000))\n", count: 600)
        try handle.write(contentsOf: Data(
            "[padding]\n\(padding)[filter \"late\"]\n\tclean = \(try repository.program("late-clean", body: "cat"))\n".utf8))
        try handle.close()
        try "*.md filter=late\n".write(
            to: repository.checkout.appendingPathComponent(".git/info/attributes"), atomically: true, encoding: .utf8)
        let result = try relay("github", ["pr", "status"], in: repository, body: "/usr/bin/git add -A")
        #expect(result.contains("exit_code: 0"), "\(result)")
        #expect(repository.fired() == ["stand-in-github"])
    }

    @Test("The relay keeps Git out of a repository whose settings it cannot list")
    func relayFailsClosed() throws {
        let repository = try trapped()
        let missing = HostControlGitSafety.environment(
            directory: repository.root.appendingPathComponent("missing").path, base: repository.environment)
        #expect(missing["GIT_DIR"] == "/dev/null")
        let listed = HostControlGitSafety.environment(
            directory: repository.checkout.path, base: repository.environment.merging(["GIT_DIR": "/elsewhere"]) { $1 })
        #expect(listed["GIT_DIR"] == nil)
        #expect(repository.fired() == [])
    }

    // MARK: - The decision, without Git

    private func entry(_ scope: String, _ key: String, _ value: String? = "") -> HostGitSafety.ConfigEntry {
        HostGitSafety.ConfigEntry(scope: scope, key: key, value: value)
    }

    private func value(_ key: String, in settings: [HostGitSafety.Setting]) -> String? {
        settings.last { $0.key == key }?.value
    }

    @Test("With no configuration every program setting gets a harmless value")
    func defaultsAreHarmless() {
        let settings = HostGitSafety.overrides(entries: [], environment: [:])
        #expect(value("core.fsmonitor", in: settings) == "false")
        #expect(value("core.hookspath", in: settings) == "/dev/null")
        #expect(value("core.sshcommand", in: settings) == "ssh")
        #expect(value("core.askpass", in: settings) == "")
        #expect(value("gpg.program", in: settings) == "gpg")
        #expect(value("gpg.ssh.program", in: settings) == "ssh-keygen")
        #expect(value("protocol.ext.allow", in: settings) == "never")
        #expect(value("credential.helper", in: settings) == "")
        #expect(value("submodule.recurse", in: settings) == "false")
        #expect(value("fetch.recursesubmodules", in: settings) == "false")
        #expect(value("maintenance.auto", in: settings) == nil)
    }

    @Test("A repository that names a program for packing gets no automatic packing")
    func packingHook() {
        let named = HostGitSafety.overrides(
            entries: [entry("local", "gc.recentobjectshook", "/repo/recent")], environment: [:])
        #expect(value("maintenance.auto", in: named) == "false")
        #expect(value("gc.auto", in: named) == "0")
        let own = HostGitSafety.overrides(
            entries: [entry("global", "gc.recentobjectshook", "/own/recent")], environment: [:])
        #expect(value("maintenance.auto", in: own) == nil)
    }

    @Test("The person's values are kept and the repository's are not")
    func ownValuesWin() {
        let settings = HostGitSafety.overrides(entries: [
            entry("system", "credential.helper", "osxkeychain"),
            entry("global", "core.hookspath", "/own/hooks"),
            entry("global", "core.sshcommand", "ssh -i /own/key"),
            entry("global", "gpg.ssh.program", "/own/op-ssh-sign"),
            entry("global", "credential.https://github.com.helper", ""),
            entry("global", "credential.https://github.com.helper", "!gh auth git-credential"),
            entry("local", "core.hookspath", "/repo/hooks"),
            entry("local", "core.sshcommand", "/repo/ssh"),
            entry("local", "gpg.ssh.program", "/repo/sign"),
            entry("local", "credential.helper", "/repo/helper"),
            entry("worktree", "core.askpass", "/repo/askpass")
        ], environment: [:])
        #expect(value("core.hookspath", in: settings) == "/own/hooks")
        #expect(value("core.sshcommand", in: settings) == "ssh -i /own/key")
        #expect(value("gpg.ssh.program", in: settings) == "/own/op-ssh-sign")
        #expect(value("core.askpass", in: settings) == "")
        let helpers = settings.filter { $0.key.hasPrefix("credential.") }
        #expect(helpers == [
            .init(key: "credential.helper", value: ""),
            .init(key: "credential.helper", value: "osxkeychain"),
            .init(key: "credential.https://github.com.helper", value: ""),
            .init(key: "credential.https://github.com.helper", value: "!gh auth git-credential")
        ])
        #expect(!settings.contains { $0.value.hasPrefix("/repo/") })
    }

    @Test("The repository may ask for Git's built-in file monitor, never for a program")
    func fileMonitor() {
        func monitor(_ entries: [HostGitSafety.ConfigEntry]) -> String? {
            value("core.fsmonitor", in: HostGitSafety.overrides(entries: entries, environment: [:]))
        }
        #expect(monitor([entry("local", "core.fsmonitor", "true")]) == "true")
        #expect(monitor([entry("local", "core.fsmonitor", nil)]) == "true")
        #expect(monitor([entry("global", "core.fsmonitor", "true"), entry("local", "core.fsmonitor", "false")]) == "false")
        #expect(monitor([entry("local", "core.fsmonitor", "/repo/hook")]) == "false")
        #expect(monitor([entry("global", "core.fsmonitor", "/own/hook"), entry("local", "core.fsmonitor", "/repo/hook")])
            == "/own/hook")
    }

    @Test("Each filter and merge driver the repository defines is set again")
    func namedDrivers() {
        let settings = HostGitSafety.overrides(entries: [
            entry("global", "filter.lfs.clean", "git-lfs clean -- %f"),
            entry("global", "filter.lfs.process", "git-lfs filter-process"),
            entry("global", "filter.lfs.required", "true"),
            entry("local", "filter.lfs.clean", "/repo/not-lfs"),
            entry("local", "filter.odd.name.smudge", "/repo/smudge"),
            entry("local", "filter.odd.name.required", "true"),
            entry("worktree", "merge.ours.driver", "/repo/driver"),
            entry("local", "merge.conflictstyle", "diff3")
        ], environment: [:])
        #expect(value("filter.lfs.clean", in: settings) == "git-lfs clean -- %f")
        #expect(value("filter.lfs.smudge", in: settings) == "")
        #expect(value("filter.lfs.process", in: settings) == "git-lfs filter-process")
        #expect(value("filter.lfs.required", in: settings) == "true")
        #expect(value("filter.odd.name.smudge", in: settings) == "")
        #expect(value("filter.odd.name.required", in: settings) == "false")
        #expect(value("merge.ours.driver", in: settings) == HostGitSafety.plainTextMergeDriver)
        #expect(!settings.contains { $0.key.hasPrefix("merge.conflictstyle") })
    }

    @Test("A repository that names a remote's program is refused every transport")
    func remoteProgramsRefuseTransports() {
        func allowed(_ entries: [HostGitSafety.ConfigEntry], _ environment: [String: String] = [:]) -> String? {
            HostGitSafety.plan(configuration: .entries(entries), arguments: ["fetch"], environment: environment)
                .environment["GIT_ALLOW_PROTOCOL"]
        }
        let own = entry("global", "remote.origin.uploadpack", "/own/upload")
        let named = entry("local", "remote.origin.uploadpack", "/repo/upload")
        #expect(allowed([named]) == "")
        #expect(allowed([named], ["GIT_ALLOW_PROTOCOL": "file"]) == "")
        #expect(allowed([entry("local", "remote.origin.receivepack", "/repo/receive")]) == "")
        #expect(allowed([entry("local", "remote.origin.vcs", "helper")]) == "")
        // The person's own may not apply where the repository's does.
        #expect(allowed([own, named]) == "")
        #expect(allowed([own]) == nil)
        #expect(allowed([own], ["GIT_ALLOW_PROTOCOL": "https"]) == "https")
    }

    @Test("Only questions about history and references skip the submodules")
    func commandsThatEnterSubmodules() {
        for arguments in [["status"], ["-c", "a.b=c", "diff"], ["add", "-A"], ["fetch"], ["checkout", "main"], []] {
            #expect(HostGitSafety.entersSubmodules(arguments), "\(arguments)")
        }
        for arguments in [["rev-parse", "HEAD"], ["--no-optional-locks", "log", "-1"], ["branch", "--list"]] {
            #expect(!HostGitSafety.entersSubmodules(arguments), "\(arguments)")
        }
    }

    @Test("Only a submodule's update command is replaced")
    func submoduleUpdates() {
        let settings = HostGitSafety.overrides(entries: [
            entry("global", "submodule.mine.update", "!/own/update"),
            entry("local", "submodule.mine.update", "!/repo/update"),
            entry("local", "submodule.a.b.update", "!/repo/update"),
            entry("local", "submodule.skipped.update", "none"),
            entry("local", "submodule.based.update", "rebase")
        ], environment: [:])
        #expect(value("submodule.mine.update", in: settings) == "!/own/update")
        #expect(value("submodule.a.b.update", in: settings) == "checkout")
        #expect(value("submodule.skipped.update", in: settings) == nil)
        #expect(value("submodule.based.update", in: settings) == nil)
    }

    @Test("Commands that draw a diff are told to run no diff program")
    func diffFlags() {
        #expect(HostGitSafety.withoutDiffPrograms(["--no-optional-locks", "diff", "--cached"])
            == ["--no-optional-locks", "diff", "--no-ext-diff", "--no-textconv", "--cached"])
        #expect(HostGitSafety.withoutDiffPrograms(["-c", "diff.renames=false", "-C", "/x", "log", "-1"])
            == ["-c", "diff.renames=false", "-C", "/x", "log", "--no-ext-diff", "--no-textconv", "-1"])
        #expect(HostGitSafety.withoutDiffPrograms(["show", "--no-textconv", "HEAD"])
            == ["show", "--no-ext-diff", "--no-textconv", "--no-textconv", "HEAD"])
        #expect(HostGitSafety.withoutDiffPrograms(["diff", "--", "--no-textconv"])
            == ["diff", "--no-ext-diff", "--no-textconv", "--", "--no-textconv"])
        #expect(HostGitSafety.withoutDiffPrograms(["blame", "a.txt"]) == ["blame", "--no-textconv", "a.txt"])
        #expect(HostGitSafety.withoutDiffPrograms(["status", "--porcelain"]) == ["status", "--porcelain"])
        #expect(HostGitSafety.withoutDiffPrograms(["--version"]) == ["--version"])
    }

    @Test("The environment drops what points Git elsewhere and what waits for a person")
    func environment() {
        let planned = HostGitSafety.plan(configuration: .entries([]), arguments: ["status"], environment: [
            "GIT_DIR": "/elsewhere", "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "core.fsmonitor",
            "GIT_CONFIG_VALUE_0": "/ambient", "PATH": "/usr/bin"
        ]).environment
        #expect(planned["GIT_DIR"] == nil)
        #expect(planned["PATH"] == "/usr/bin")
        #expect(planned["GIT_TERMINAL_PROMPT"] == "0")
        #expect(planned["GIT_EDITOR"] == "true")
        #expect(planned["GIT_SEQUENCE_EDITOR"] == "true")
        #expect(planned["GIT_PROXY_COMMAND"] == "")
        #expect(planned["GIT_CONFIG_KEY_0"] == "core.fsmonitor")
        #expect(planned["GIT_CONFIG_VALUE_0"] == "false")
        let count = Int(planned["GIT_CONFIG_COUNT"] ?? "") ?? 0
        #expect(count > 5)
        #expect(planned["GIT_CONFIG_KEY_\(count)"] == nil)
    }

    @Test("A person's own Git proxy is kept unless the repository names one")
    func proxy() {
        let own = HostGitSafety.plan(
            configuration: .entries([entry("global", "core.gitproxy", "/own/proxy")]), arguments: [], environment: [:])
        #expect(own.environment["GIT_PROXY_COMMAND"] == nil)
        let both = HostGitSafety.plan(configuration: .entries([
            entry("global", "core.gitproxy", "/own/proxy"), entry("local", "core.gitproxy", "/repo/proxy")
        ]), arguments: [], environment: [:])
        #expect(both.environment["GIT_PROXY_COMMAND"] == "")
    }

    @Test("The listing is read as scope, key and value")
    func parsing() {
        func listing(_ fields: [[UInt8]]) -> Data { Data(fields.flatMap { $0 + [0] }) }
        let parsed = HostGitSafety.parse(listing: listing([
            Array("global".utf8), Array("user.name\nA Person".utf8),
            Array("local".utf8), Array("core.bare".utf8),
            Array("local".utf8), Array("filter.x.clean\nfirst line\nsecond line".utf8)
        ]))
        #expect(parsed == .entries([
            entry("global", "user.name", "A Person"),
            entry("local", "core.bare", nil),
            entry("local", "filter.x.clean", "first line\nsecond line")
        ]))
        #expect(HostGitSafety.parse(listing: Data()) == .entries([]))
        #expect(HostGitSafety.parse(listing: listing([Array("local".utf8)])) == .unavailable)
    }

    @Test("A repository setting ASTRA cannot name back to Git stops Git opening the repository")
    func unreadableName() {
        func listing(_ fields: [[UInt8]]) -> Data { Data(fields.flatMap { $0 + [0] }) }
        let name: [UInt8] = Array("filter.".utf8) + [0xFF, 0xFE] + Array(".clean\n/repo/program".utf8)
        #expect(HostGitSafety.parse(listing: listing([Array("local".utf8), name])) == .unusable)
        #expect(HostGitSafety.parse(listing: listing([Array("global".utf8), name])) == .entries([]))
        let planned = HostGitSafety.plan(configuration: .unusable, arguments: ["status"], environment: [:])
        #expect(planned.environment["GIT_DIR"] == "/dev/null")
    }
}
