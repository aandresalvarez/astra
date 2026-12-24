import Foundation
import Darwin
import Testing
import ASTRAPersistence
import ASTRAModels
@testable import ASTRA
import ASTRACore

@Suite("Execution Sandbox")
struct ExecutionSandboxTests {

    // MARK: - Helpers

    private func makePlan(
        runtime: AgentRuntimeID = .claudeCode,
        executablePath: String = "/usr/local/bin/claude",
        arguments: [String] = ["--print", "do work"],
        currentDirectory: String = "/tmp/astra-workspace",
        environment: [String: String] = ["HOME": "/tmp/astra-home"],
        directoriesToCreate: [String] = [],
        sandboxReadablePaths: [String] = [],
        sandboxProtectedWriteDenyPaths: [String] = [],
        commandPlannedFields: [String: String] = [:],
        pathMapper: ExecutionEnvironmentPathMapper? = nil,
        executionEnvironment: WorkspaceExecutionEnvironment = .host
    ) -> AgentRuntimeProcessLaunchPlan {
        AgentRuntimeProcessLaunchPlan(
            runtime: runtime,
            executablePath: executablePath,
            arguments: arguments,
            currentDirectory: currentDirectory,
            environment: environment,
            browserShimDirectory: nil,
            providerVersion: nil,
            parsesJSONLines: true,
            directoriesToCreate: directoriesToCreate,
            sandboxReadablePaths: sandboxReadablePaths,
            sandboxProtectedWriteDenyPaths: sandboxProtectedWriteDenyPaths,
            providerDetectedFields: [:],
            commandPlannedFields: commandPlannedFields,
            pathMapper: pathMapper,
            executionEnvironment: executionEnvironment
        )
    }

    // MARK: - Enforcement parsing

    @Test("Enforcement parsing defaults unknown values to best effort")
    func enforcementParsing() {
        #expect(ExecutionSandboxEnforcement.normalized(nil) == .bestEffort)
        #expect(ExecutionSandboxEnforcement.normalized("off") == .off)
        #expect(ExecutionSandboxEnforcement.normalized("disabled") == .off)
        #expect(ExecutionSandboxEnforcement.normalized("strict") == .strict)
        #expect(ExecutionSandboxEnforcement.normalized("best-effort") == .bestEffort)
        #expect(ExecutionSandboxEnforcement.normalized("nonsense") == .bestEffort)
    }

    @Test("Read scope parsing defaults unknown values to audit")
    func readScopeParsing() {
        #expect(ExecutionSandboxReadScope.normalized(nil) == .audit)
        #expect(ExecutionSandboxReadScope.normalized("open") == .open)
        #expect(ExecutionSandboxReadScope.normalized("write-only") == .open)
        #expect(ExecutionSandboxReadScope.normalized("audit") == .audit)
        #expect(ExecutionSandboxReadScope.normalized("enforce") == .enforce)
        #expect(ExecutionSandboxReadScope.normalized("nonsense") == .audit)
    }

    // MARK: - Profile generation

    @Test("Profile denies writes then re-allows one param per writable root")
    func profileShape() {
        let profile = ExecutionSandbox.makeProfile(writableRootCount: 3, allowNetwork: true)
        #expect(profile.contains("(allow default)"))
        #expect(profile.contains("(deny file-write*)"))
        #expect(profile.contains("(subpath (param \"ROOT_0\"))"))
        #expect(profile.contains("(subpath (param \"ROOT_1\"))"))
        #expect(profile.contains("(subpath (param \"ROOT_2\"))"))
        #expect(!profile.contains("ROOT_3"))
        #expect(profile.contains("(subpath \"/dev\")"))
        // Network allowed by default -> no network deny line.
        #expect(!profile.contains("(deny network*)"))
    }

    @Test("Strict read-scope profile denies reads then re-allows readable roots")
    func profileStrictReadScopeShape() {
        let profile = ExecutionSandbox.makeProfile(
            writableRootCount: 1,
            readableRootCount: 2,
            allowNetwork: true,
            readScope: .enforce
        )

        #expect(profile.contains("(deny file-read*)"))
        #expect(profile.contains("(allow file-read*"))
        #expect(profile.contains("(subpath (param \"READ_ROOT_0\"))"))
        #expect(profile.contains("(subpath (param \"READ_ROOT_1\"))"))
        #expect(!profile.contains("READ_ROOT_2"))
        #expect(!profile.contains("(debug deny file-read*)"))
    }

    @Test("Strict read-scope profile allows readable root metadata literals")
    func profileStrictReadScopeAllowsReadableMetadataLiterals() {
        let profile = ExecutionSandbox.makeProfile(
            writableRootCount: 1,
            readableRootCount: 1,
            readableMetadataRootCount: 1,
            allowNetwork: true,
            readScope: .enforce
        )
        let args = ExecutionSandbox.makeArguments(
            profile: profile,
            writableRoots: ["/tmp/astra-workspace"],
            readableRoots: ["/opt/homebrew"],
            readableMetadataRoots: ["/opt"],
            executablePath: "/bin/echo",
            arguments: ["hello"]
        )

        #expect(profile.contains("(literal (param \"READ_LITERAL_ROOT_0\"))"))
        #expect(args.contains("READ_LITERAL_ROOT_0=/opt"))
        // Metadata roots are granted metadata-only (stat/traverse), NOT full
        // file-read* — so the process can resolve paths through ancestor dirs
        // like /Users without being able to list their contents.
        let metadataBlock = profile.range(of: "(allow file-read-metadata")
        #expect(metadataBlock != nil)
        if let metadataBlock {
            let literalRange = profile.range(of: "(literal (param \"READ_LITERAL_ROOT_0\"))")
            #expect(literalRange != nil)
            if let literalRange {
                #expect(literalRange.lowerBound > metadataBlock.lowerBound)
            }
        }
    }

    @Test("Audit read-scope profile reports would-deny reads without disabling write denies")
    func profileAuditReadScopeShape() {
        let profile = ExecutionSandbox.makeProfile(
            writableRootCount: 1,
            readableRootCount: 1,
            allowNetwork: true,
            readScope: .audit
        )

        #expect(profile.contains("(debug deny file-read*)"))
        #expect(profile.contains("(allow file-read*"))
        #expect(profile.contains("(subpath (param \"READ_ROOT_0\"))"))
        #expect(profile.contains("(deny file-write*)"))
    }

    @Test("Offline profile denies network")
    func offlineProfile() {
        let profile = ExecutionSandbox.makeProfile(writableRootCount: 1, allowNetwork: false)
        #expect(profile.contains("(deny network*)"))
    }

    // MARK: - Argument assembly

    @Test("Arguments pass paths as -D params, never interpolated into the profile")
    func argumentAssembly() {
        // A path containing characters that would break a naively interpolated
        // profile: a space, a quote, and a paren.
        let nastyRoot = "/tmp/weird (dir) \"name\""
        let profile = ExecutionSandbox.makeProfile(writableRootCount: 1, allowNetwork: true)
        let args = ExecutionSandbox.makeArguments(
            profile: profile,
            writableRoots: [nastyRoot],
            readableRoots: ["/tmp/readable"],
            executablePath: "/bin/echo",
            arguments: ["hello", "world"]
        )

        #expect(args[0] == "-p")
        #expect(args[1] == profile)
        #expect(args.contains("-D"))
        #expect(args.contains("ROOT_0=\(nastyRoot)"))
        #expect(args.contains("READ_ROOT_0=/tmp/readable"))

        // The raw path must not appear inside the profile string itself.
        #expect(!profile.contains(nastyRoot))

        // The real command + args come last, in order.
        let echoIndex = args.firstIndex(of: "/bin/echo")
        #expect(echoIndex != nil)
        if let echoIndex {
            #expect(args[echoIndex...] == ["/bin/echo", "hello", "world"])
        }
    }

    // MARK: - Canonicalization

    @Test("Canonicalize expands tilde, normalizes firmlinks, and rejects empty")
    func canonicalization() {
        #expect(ExecutionSandbox.canonicalize("") == nil)
        #expect(ExecutionSandbox.canonicalize("   ") == nil)
        #expect(ExecutionSandbox.canonicalize("/tmp") == "/private/tmp")
        #expect(ExecutionSandbox.canonicalize("/tmp/foo") == "/private/tmp/foo")
        // A /private path is left intact (no double prefix).
        #expect(ExecutionSandbox.canonicalize("/private/tmp/foo") == "/private/tmp/foo")
        let home = ExecutionSandbox.canonicalize("~")
        #expect(home != nil)
        #expect(home?.hasPrefix("/") == true)
    }

    // MARK: - Writable roots

    @Test("Writable roots include workspace, temp, and narrow inherited HOME provider state")
    func writableRoots() {
        let plan = makePlan(
            currentDirectory: "/tmp/astra-workspace",
            environment: ["HOME": "/tmp/astra-home", "TMPDIR": "/tmp"],
            directoriesToCreate: ["/tmp/astra-workspace/.astra/tasks/ab"]
        )
        let workspace = ExecutionSandbox.canonicalize(plan.currentDirectory)!
        let roots = ExecutionSandbox.writableRoots(
            plan: plan,
            providerHomeDirectory: "",
            canonicalWorkspace: workspace
        )
        #expect(roots.contains(workspace))
        #expect(roots.contains("/private/tmp/astra-workspace/.astra/tasks/ab"))
        #expect(roots.contains("/private/tmp/astra-home/.claude"))
        #expect(!roots.contains("/private/tmp/astra-home"))
        #expect(!roots.contains("/private/tmp/astra-home/.cache"))
        #expect(roots.contains("/private/tmp")) // TMPDIR + "/tmp" both canonicalize here
        // No duplicates.
        #expect(roots.count == Set(roots).count)
    }

    @Test("Readable and narrow writable provider state can use HOME without granting HOME")
    func providerStateRootsIncludeClaudeApplicationSupport() {
        let plan = makePlan(
            runtime: .claudeCode,
            currentDirectory: "/tmp/astra-workspace",
            environment: ["HOME": "/tmp/astra-home", "TMPDIR": "/tmp"]
        )
        let workspace = ExecutionSandbox.canonicalize(plan.currentDirectory)!
        let readableRoots = ExecutionSandbox.readableRoots(
            plan: plan,
            providerHomeDirectory: "",
            canonicalWorkspace: workspace
        )
        let writableRoots = ExecutionSandbox.writableRoots(
            plan: plan,
            providerHomeDirectory: "",
            canonicalWorkspace: workspace
        )

        #expect(readableRoots.contains("/private/tmp/astra-home/Library/Application Support/Claude"))
        #expect(writableRoots.contains("/private/tmp/astra-home/.claude"))
        #expect(writableRoots.contains("/private/tmp/astra-home/.claude.json"))
        #expect(writableRoots.contains("/private/tmp/astra-home/Library/Application Support/Claude"))
        #expect(!writableRoots.contains("/private/tmp/astra-home"))
        #expect(!writableRoots.contains("/private/tmp/astra-home/.config"))
    }

    @Test("Claude Bash session env parent is writable without granting HOME")
    func claudeSessionEnvParentIsWritableFromLaunchHome() {
        let plan = makePlan(
            runtime: .claudeCode,
            currentDirectory: "/tmp/astra-workspace",
            environment: ["HOME": "/tmp/astra-home", "TMPDIR": "/tmp"]
        )
        let workspace = ExecutionSandbox.canonicalize(plan.currentDirectory)!
        let roots = ExecutionSandbox.writableRoots(
            plan: plan,
            providerHomeDirectory: "",
            canonicalWorkspace: workspace
        )

        #expect(roots.contains("/private/tmp/astra-home/.claude"))
        #expect(!roots.contains("/private/tmp/astra-home"))
    }

    @Test("Registered runtime home-state contracts drive inherited HOME writable roots")
    func registeredRuntimeHomeStateContractsDriveWritableRoots() throws {
        let expectedInherited: [AgentRuntimeID: [String]] = [
            .claudeCode: [".claude", ".claude.json", "Library/Application Support/Claude"],
            .copilotCLI: [".copilot", "Library/Caches/copilot"],
            .antigravityCLI: [".antigravity", ".gemini"],
            .codexCLI: [".codex"],
            .cursorCLI: [".cursor"],
            .openCodeCLI: [".config/opencode", ".cache/opencode", ".local/share/opencode", ".local/state/opencode"]
        ]

        #expect(Set(expectedInherited.keys) == Set(AgentRuntimeAdapterRegistry.runtimeIDs))
        for runtime in AgentRuntimeAdapterRegistry.runtimeIDs {
            let home = "/tmp/astra-home-\(runtime.rawValue)"
            let plan = makePlan(
                runtime: runtime,
                currentDirectory: "/tmp/astra-workspace-\(runtime.rawValue)",
                environment: ["HOME": home, "TMPDIR": "/tmp"]
            )
            let workspace = ExecutionSandbox.canonicalize(plan.currentDirectory)!
            let roots = ExecutionSandbox.writableRoots(
                plan: plan,
                providerHomeDirectory: "",
                canonicalWorkspace: workspace
            )

            #expect(!roots.contains("/private\(home)"))
            #expect(!roots.contains("/private\(home)/.cache"))
            #expect(!roots.contains("/private\(home)/.config"))
            for relativePath in try #require(expectedInherited[runtime]) {
                #expect(roots.contains("/private\(home)/\(relativePath)"))
            }
        }
    }

    @Test("Sandbox wrapping preserves execution environment metadata")
    func sandboxWrappingPreservesExecutionEnvironmentMetadata() throws {
        let mount = ExecutionEnvironmentMount(
            hostPath: "/tmp/astra-workspace",
            containerPath: "/workspace",
            access: .readWrite,
            role: .workspace
        )
        let mapper = ExecutionEnvironmentPathMapper(mounts: [mount])
        let environment = WorkspaceExecutionEnvironment(
            id: "test-docker-image",
            kind: .dockerImage,
            displayName: "Test Docker Image",
            image: "astra-test:latest",
            providerPlacement: .host,
            mounts: [mount]
        )
        let plan = makePlan(
            runtime: .claudeCode,
            executablePath: "/bin/echo",
            currentDirectory: "/tmp/astra-workspace",
            environment: ["HOME": "/tmp/astra-home", "TMPDIR": "/tmp"],
            commandPlannedFields: ["workspace_executor": "docker"],
            pathMapper: mapper,
            executionEnvironment: environment
        )

        let decision = ExecutionSandbox.decide(
            plan: plan,
            providerHomeDirectory: "",
            settings: ExecutionSandboxSettings(
                enforcement: .strict,
                wrappedRuntimes: [.claudeCode],
                allowNetwork: true,
                readScope: .audit
            )
        )

        guard case .applied(let wrapped, _) = decision else {
            Issue.record("Expected sandbox to wrap the Docker-host-provider launch plan")
            return
        }
        #expect(wrapped.pathMapper == mapper)
        #expect(wrapped.executionEnvironment == environment)
        #expect(wrapped.sandboxHomeStateAccess == plan.sandboxHomeStateAccess)
        #expect(wrapped.commandPlannedFields["workspace_executor"] == "docker")
    }

    @Test("Copilot provider state roots omit Claude application support")
    func copilotProviderStateRootsOmitClaudeApplicationSupport() {
        let plan = makePlan(
            runtime: .copilotCLI,
            executablePath: "/usr/local/bin/copilot",
            currentDirectory: "/tmp/astra-workspace",
            environment: ["HOME": "/tmp/astra-home", "TMPDIR": "/tmp"]
        )
        let workspace = ExecutionSandbox.canonicalize(plan.currentDirectory)!
        let readableRoots = ExecutionSandbox.readableRoots(
            plan: plan,
            providerHomeDirectory: "",
            canonicalWorkspace: workspace
        )
        let writableRoots = ExecutionSandbox.writableRoots(
            plan: plan,
            providerHomeDirectory: "",
            canonicalWorkspace: workspace
        )

        #expect(!readableRoots.contains("/private/tmp/astra-home/Library/Application Support/Claude"))
        #expect(!writableRoots.contains("/private/tmp/astra-home/Library/Application Support/Claude"))
    }

    @Test("Claude auth readable roots grant login keychain without metadata")
    func claudeAuthReadableRootsGrantLoginKeychainWithoutMetadata() {
        let userHome = "/tmp/astra-claude-user-\(UUID().uuidString)"
        let plan = makePlan(
            runtime: .claudeCode,
            currentDirectory: "/tmp/astra-workspace",
            environment: ["HOME": userHome, "TMPDIR": "/tmp"],
            sandboxReadablePaths: ClaudeCodeRuntime.authReadablePaths(userHome: userHome)
        )
        let workspace = ExecutionSandbox.canonicalize(plan.currentDirectory)!
        let readableRoots = ExecutionSandbox.readableRoots(
            plan: plan,
            providerHomeDirectory: "",
            canonicalWorkspace: workspace
        )
        let keychains = (userHome as NSString).appendingPathComponent("Library/Keychains")
        let loginKeychain = (keychains as NSString).appendingPathComponent("login.keychain-db")
        let metadataKeychain = (keychains as NSString).appendingPathComponent("metadata.keychain-db")

        #expect(readableRoots.contains(loginKeychain))
        #expect(!readableRoots.contains(metadataKeychain))
        #expect(!readableRoots.contains(keychains))
    }

    @Test("Cursor auth readable roots grant login keychain without metadata")
    func cursorAuthReadableRootsGrantLoginKeychainWithoutMetadata() {
        let userHome = "/tmp/astra-cursor-user-\(UUID().uuidString)"
        let plan = makePlan(
            runtime: .cursorCLI,
            currentDirectory: "/tmp/astra-workspace",
            environment: ["HOME": userHome, "TMPDIR": "/tmp"],
            sandboxReadablePaths: CursorCLIRuntime.authReadablePaths(userHome: userHome)
        )
        let workspace = ExecutionSandbox.canonicalize(plan.currentDirectory)!
        let readableRoots = ExecutionSandbox.readableRoots(
            plan: plan,
            providerHomeDirectory: "",
            canonicalWorkspace: workspace
        )
        let keychains = (userHome as NSString).appendingPathComponent("Library/Keychains")
        let loginKeychain = (keychains as NSString).appendingPathComponent("login.keychain-db")
        let metadataKeychain = (keychains as NSString).appendingPathComponent("metadata.keychain-db")
        let writableRoots = ExecutionSandbox.writableRoots(
            plan: plan,
            providerHomeDirectory: "",
            canonicalWorkspace: workspace
        )

        #expect(readableRoots.contains(loginKeychain))
        #expect(!readableRoots.contains(metadataKeychain))
        #expect(!readableRoots.contains(keychains))
        // Read-only: the auth grant must never become writable.
        #expect(!writableRoots.contains(loginKeychain))
    }

    @Test("Antigravity auth readable roots grant login keychain without metadata")
    func antigravityAuthReadableRootsGrantLoginKeychainWithoutMetadata() {
        let userHome = "/tmp/astra-antigravity-user-\(UUID().uuidString)"
        let plan = makePlan(
            runtime: .antigravityCLI,
            currentDirectory: "/tmp/astra-workspace",
            environment: ["HOME": userHome, "TMPDIR": "/tmp"],
            sandboxReadablePaths: AntigravityCLIRuntime.authReadablePaths(userHome: userHome)
        )
        let workspace = ExecutionSandbox.canonicalize(plan.currentDirectory)!
        let readableRoots = ExecutionSandbox.readableRoots(
            plan: plan,
            providerHomeDirectory: "",
            canonicalWorkspace: workspace
        )
        let keychains = (userHome as NSString).appendingPathComponent("Library/Keychains")
        let loginKeychain = (keychains as NSString).appendingPathComponent("login.keychain-db")
        let metadataKeychain = (keychains as NSString).appendingPathComponent("metadata.keychain-db")
        let writableRoots = ExecutionSandbox.writableRoots(
            plan: plan,
            providerHomeDirectory: "",
            canonicalWorkspace: workspace
        )

        #expect(readableRoots.contains(loginKeychain))
        #expect(!readableRoots.contains(metadataKeychain))
        #expect(!readableRoots.contains(keychains))
        #expect(!writableRoots.contains(loginKeychain))
    }

    @Test("Claude Vertex ADC readable roots grant gcloud credentials without home")
    func claudeVertexADCReadableRootsGrantGcloudCredentialsWithoutHome() {
        let userHome = "/tmp/astra-claude-user-\(UUID().uuidString)"
        let plan = makePlan(
            runtime: .claudeCode,
            currentDirectory: "/tmp/astra-workspace",
            environment: ["HOME": userHome, "TMPDIR": "/tmp"],
            sandboxReadablePaths: ClaudeCodeRuntime.vertexADCReadablePaths(
                isVertexEnabled: true,
                userHome: userHome
            )
        )
        let workspace = ExecutionSandbox.canonicalize(plan.currentDirectory)!
        let readableRoots = ExecutionSandbox.readableRoots(
            plan: plan,
            providerHomeDirectory: "",
            canonicalWorkspace: workspace
        )
        let gcloudConfig = (userHome as NSString).appendingPathComponent(".config/gcloud")
        let adcFile = (gcloudConfig as NSString).appendingPathComponent("application_default_credentials.json")

        #expect(readableRoots.contains(gcloudConfig))
        #expect(readableRoots.contains(adcFile))
        #expect(!readableRoots.contains(userHome))
        #expect(!readableRoots.contains((userHome as NSString).appendingPathComponent(".config")))
    }

    @Test("Claude Vertex ADC readable roots are disabled outside Vertex")
    func claudeVertexADCReadableRootsAreDisabledOutsideVertex() {
        let userHome = "/tmp/astra-claude-user-\(UUID().uuidString)"

        #expect(ClaudeCodeRuntime.vertexADCReadablePaths(isVertexEnabled: false, userHome: userHome).isEmpty)
    }

    @Test("Readable roots include explicit roots, provider state, and system toolchain roots")
    func readableRoots() {
        let plan = makePlan(
            executablePath: "/tmp/provider/bin/claude",
            currentDirectory: "/tmp/astra-workspace",
            environment: ["HOME": "/tmp/astra-home", "TMPDIR": "/tmp"],
            directoriesToCreate: ["/tmp/astra-workspace/.astra/tasks/ab"],
            sandboxReadablePaths: ["/tmp/astra-mcp-configs"]
        )
        let workspace = ExecutionSandbox.canonicalize(plan.currentDirectory)!
        let roots = ExecutionSandbox.readableRoots(
            plan: plan,
            providerHomeDirectory: "",
            additionalReadablePaths: ["/tmp/extra-input"],
            canonicalWorkspace: workspace
        )

        #expect(roots.contains(workspace))
        #expect(roots.contains("/private/tmp/extra-input"))
        #expect(roots.contains("/private/tmp/astra-mcp-configs"))
        #expect(roots.contains("/private/tmp/astra-home/.claude"))
        #expect(roots.contains("/private/tmp/provider/bin"))
        #expect(roots.contains("/System"))
        #expect(roots.contains("/usr"))
        #expect(roots.contains("/opt/homebrew"))
        #expect(roots.contains("/Library/Frameworks"))
        #expect(roots.contains("/Library/Managed Preferences"))
        #expect(roots.contains("/Library/Preferences"))
        #expect(roots.contains { $0.hasPrefix("/Applications/Xcode") && $0.hasSuffix(".app") })
        #expect(roots.contains("/private/var/select"))
        #expect(roots.contains("/var/select"))
        #expect(!roots.contains("/Applications"))
        #expect(roots.count == Set(roots).count)
    }

    @Test("Readable metadata roots include parent chain for Homebrew executables")
    func readableMetadataRootsIncludeParentChainForHomebrewExecutables() {
        let roots = ExecutionSandbox.readableMetadataRoots(for: [
            "/opt/homebrew",
            "/opt/homebrew/bin"
        ])

        #expect(roots.contains("/opt"))
        #expect(roots.contains("/opt/homebrew"))
        #expect(roots.contains("/opt/homebrew/bin"))
        #expect(!roots.contains("/"))
        #expect(roots.count == Set(roots).count)
    }

    @Test("Readable metadata roots include visible var spelling for private var runtime roots")
    func readableMetadataRootsIncludeVisibleVarSpellingForPrivateVarRuntimeRoots() {
        let roots = ExecutionSandbox.readableMetadataRoots(for: ["/private/var/run"])

        #expect(roots.contains("/private/var/run"))
        #expect(roots.contains("/private/var"))
        #expect(roots.contains("/var/run"))
        #expect(roots.contains("/var"))
        #expect(roots.count == Set(roots).count)
    }

    @Test("Write-only SSH parent does not become a readable root")
    func writeOnlySSHParentDoesNotBecomeReadableRoot() {
        let workspace = "/tmp/astra-workspace"
        let sshDirectory = "/tmp/astra-home/.ssh"
        let sshConfig = "\(sshDirectory)/config"
        let identityFile = "\(sshDirectory)/google_compute_engine"
        let knownHosts = "\(sshDirectory)/known_hosts"
        let plan = makePlan(
            runtime: .claudeCode,
            executablePath: "/bin/sh",
            currentDirectory: workspace,
            sandboxReadablePaths: [sshConfig, identityFile, knownHosts]
        )
        let canonicalWorkspace = ExecutionSandbox.canonicalize(workspace)!

        let readable = ExecutionSandbox.readableRoots(
            plan: plan,
            providerHomeDirectory: "",
            additionalReadablePaths: [sshConfig, identityFile, knownHosts],
            canonicalWorkspace: canonicalWorkspace
        )
        let writable = ExecutionSandbox.writableRoots(
            plan: plan,
            providerHomeDirectory: "",
            additionalWritablePaths: [sshDirectory, knownHosts],
            canonicalWorkspace: canonicalWorkspace
        )

        #expect(writable.contains("/private/tmp/astra-home/.ssh"))
        #expect(writable.contains("/private/tmp/astra-home/.ssh/known_hosts"))
        #expect(readable.contains("/private/tmp/astra-home/.ssh/config"))
        #expect(readable.contains("/private/tmp/astra-home/.ssh/google_compute_engine"))
        #expect(readable.contains("/private/tmp/astra-home/.ssh/known_hosts"))
        #expect(!readable.contains("/private/tmp/astra-home/.ssh"))
    }

    @Test("Strict read-scope starts the Homebrew Copilot CLI under sandbox")
    func strictReadScopeStartsHomebrewCopilotCLI() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }

        let copilotPath = "/opt/homebrew/bin/copilot"
        guard fm.isExecutableFile(atPath: copilotPath) else { return }

        let base = fm.temporaryDirectory.appendingPathComponent("astra-copilot-sandbox-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("workspace")
        let providerHome = base.appendingPathComponent("copilot-home")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        try fm.createDirectory(at: providerHome, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let environment = RuntimeProcessEnvironment.enriched(extraVariables: [
            "COPILOT_HOME": providerHome.path,
            "HOME": providerHome.path,
            "TMPDIR": fm.temporaryDirectory.path
        ])
        let plan = makePlan(
            runtime: .copilotCLI,
            executablePath: copilotPath,
            arguments: ["--version"],
            currentDirectory: workspace.path,
            environment: environment,
            directoriesToCreate: [providerHome.path]
        )

        let decision = ExecutionSandbox.decide(
            plan: plan,
            providerHomeDirectory: providerHome.path,
            settings: ExecutionSandboxSettings(enforcement: .strict, allowNetwork: true, readScope: .enforce)
        )
        guard case .applied(let wrapped, _) = decision else {
            Issue.record("Expected strict sandbox to apply, got \(decision)")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: wrapped.executablePath)
        process.arguments = wrapped.arguments
        process.environment = wrapped.environment
        process.currentDirectoryURL = workspace
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            Issue.record("Failed to launch sandboxed Copilot CLI: \(error)")
            return
        }
        let stdoutData = stdout.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let output = String(data: stdoutData + stderrData, encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            Issue.record("Sandboxed Copilot CLI exited \(process.terminationStatus): \(output)")
        }
        #expect(process.terminationStatus == 0)
        #expect(output.contains("GitHub Copilot CLI"))
    }

    @Test("Copilot startup cache roots are scoped to provider home")
    func copilotStartupCacheRootsAreScopedToProviderHome() {
        let providerHome = "/tmp/astra-copilot-home-\(UUID().uuidString)"
        let userHome = "/tmp/astra-copilot-user-\(UUID().uuidString)"
        let copilotStateHome = "\(userHome)/.copilot"
        let command = CopilotCLIRuntime.buildCommand(
            executablePath: "/opt/homebrew/bin/copilot",
            prompt: "Review issues",
            model: "claude-sonnet-4.6",
            workspacePath: "/tmp/astra-workspace",
            additionalPaths: [],
            permissionPolicy: .autonomous,
            allowedTools: [],
            timeoutSeconds: 60,
            capabilities: CopilotCLICapabilities(helpText: "--output-format=FORMAT --stream=MODE --no-ask-user --allow-all"),
            taskEnvironment: ["HOME": "/tmp/task-home", "XDG_CACHE_HOME": "/tmp/task-cache"],
            copilotHome: providerHome,
            copilotStateHome: copilotStateHome,
            userHome: userHome,
            providerEnvironment: ["HOME": "/tmp/provider-home"],
            permissionArguments: ProviderPolicyRender.copilotLaunchPermissionArguments(
                policy: .autonomous,
                allowedTools: [],
                capabilities: CopilotCLICapabilities(helpText: "--output-format=FORMAT --stream=MODE --no-ask-user --allow-all"),
                localToolCommands: [],
                runtimeSupportTools: [],
                allowAllPathsForSSHConnections: false
            )
        )
        let plan = makePlan(
            runtime: .copilotCLI,
            executablePath: command.executablePath,
            arguments: command.arguments,
            currentDirectory: "/tmp/astra-workspace",
            environment: command.environment,
            directoriesToCreate: CopilotCLIRuntime.directoriesToCreate(
                copilotHome: providerHome,
                copilotStateHome: copilotStateHome,
                userHome: userHome
            ),
            sandboxReadablePaths: CopilotCLIRuntime.authReadablePaths(userHome: userHome),
            sandboxProtectedWriteDenyPaths: CopilotCLIRuntime.configWriteDenyPaths(userHome: userHome)
        )

        let writableRoots = ExecutionSandbox.writableRoots(
            plan: plan,
            providerHomeDirectory: providerHome,
            canonicalWorkspace: "/tmp/astra-workspace"
        )
        let readableRoots = ExecutionSandbox.readableRoots(
            plan: plan,
            providerHomeDirectory: providerHome,
            canonicalWorkspace: "/tmp/astra-workspace"
        )
        let writeDenyRoots = ExecutionSandbox.protectedWriteDenyRoots(paths: plan.sandboxProtectedWriteDenyPaths, writableRoots: writableRoots)
        let userCaches = (userHome as NSString).appendingPathComponent("Library/Caches")
        let copilotUserCaches = (userHome as NSString).appendingPathComponent("Library/Caches/copilot")
        let keychains = (userHome as NSString).appendingPathComponent("Library/Keychains")
        let loginKeychain = (keychains as NSString).appendingPathComponent("login.keychain-db")
        let metadataKeychain = (keychains as NSString).appendingPathComponent("metadata.keychain-db")
        let copilotConfig = (copilotStateHome as NSString).appendingPathComponent("config.json")
        let copilotMcpConfig = (copilotStateHome as NSString).appendingPathComponent("mcp-config.json")
        let copilotSessionDB = (copilotStateHome as NSString).appendingPathComponent("session-store.db")

        #expect(command.environment["COPILOT_HOME"] == copilotStateHome)
        #expect(command.environment["HOME"] == userHome)
        #expect(command.environment["XDG_CACHE_HOME"] == "\(providerHome)/.cache")
        #expect(writableRoots.contains(providerHome))
        #expect(writableRoots.contains(copilotStateHome))
        #expect(writableRoots.contains("\(providerHome)/.cache"))
        #expect(writableRoots.contains("\(providerHome)/Library/Caches"))
        #expect(writableRoots.contains(copilotUserCaches))
        #expect(readableRoots.contains(copilotStateHome))
        #expect(readableRoots.contains("\(providerHome)/.cache"))
        #expect(readableRoots.contains("\(providerHome)/Library/Caches"))
        #expect(readableRoots.contains(copilotUserCaches))
        #expect(readableRoots.contains(loginKeychain))
        // metadata.keychain-db is intentionally not granted (credential-name leak).
        #expect(!readableRoots.contains(metadataKeychain))
        #expect(!readableRoots.contains(keychains))
        #expect(!writableRoots.contains(userCaches))
        #expect(!readableRoots.contains(userCaches))
        // Injection-sensitive shared-home config is carved back out as read-only
        // (write-deny over the writable home) while transient session state stays
        // writable, so a task cannot tamper with the next terminal session.
        #expect(writeDenyRoots.contains(copilotConfig))
        #expect(writeDenyRoots.contains(copilotMcpConfig))
        #expect(!writeDenyRoots.contains(copilotSessionDB))
    }

    @Test("Strict profile denies writes to carved-out config under a writable home")
    func strictProfileDeniesWritesToCarvedOutConfig() {
        let profile = ExecutionSandbox.makeProfile(
            writableRootCount: 1,
            protectedWriteDenyRootCount: 2,
            protectedWriteAncestorDenyRootCount: 1,
            allowNetwork: true,
            readScope: .enforce
        )
        let args = ExecutionSandbox.makeArguments(
            profile: profile,
            writableRoots: ["/tmp/copilot-home"],
            protectedWriteDenyRoots: ["/tmp/copilot-home/config.json", "/tmp/copilot-home/mcp-config.json"],
            protectedWriteAncestorDenyRoots: ["/tmp/copilot-home"],
            executablePath: "/bin/echo",
            arguments: ["hi"]
        )

        // The deny block must appear AFTER the write-allow so last-match-wins
        // makes deny win for the literal config files.
        let denyRange = profile.range(of: "(deny file-write*\n    (literal (param \"PROTECTED_WRITE_DENY_ROOT_0\"))")
        let allowRange = profile.range(of: "(allow file-write*")
        #expect(denyRange != nil)
        #expect(profile.contains("(subpath (param \"PROTECTED_WRITE_DENY_ROOT_0\"))"))
        #expect(profile.contains("(deny file-write-unlink\n    (literal (param \"PROTECTED_WRITE_ANCESTOR_DENY_ROOT_0\"))"))
        #expect(allowRange != nil)
        if let denyRange, let allowRange {
            #expect(allowRange.lowerBound < denyRange.lowerBound)
        }
        #expect(args.contains("PROTECTED_WRITE_DENY_ROOT_0=/tmp/copilot-home/config.json"))
        #expect(args.contains("PROTECTED_WRITE_DENY_ROOT_1=/tmp/copilot-home/mcp-config.json"))
        #expect(args.contains("PROTECTED_WRITE_ANCESTOR_DENY_ROOT_0=/tmp/copilot-home"))
    }

    @Test("Codex launch roots enter strict readable and writable allowlists")
    func codexLaunchRootsEnterStrictAllowlists() {
        let sandboxReadablePaths = CodexCLIRuntime.sandboxReadablePaths(
            providerHomeDirectory: "",
            environment: [
                "CODEX_HOME": "/tmp/astra-codex-env-home",
                "HOME": "/tmp/astra-home"
            ],
            processHomeDirectory: "/tmp/process-home"
        )
        let directoriesToCreate = CodexCLIRuntime.directoriesToCreate(
            providerHomeDirectory: "",
            environment: ["CODEX_HOME": "/tmp/astra-codex-env-home"]
        )
        let plan = makePlan(
            runtime: .codexCLI,
            executablePath: "/tmp/provider/bin/codex",
            currentDirectory: "/tmp/astra-workspace",
            environment: [
                "CODEX_HOME": "/tmp/astra-codex-env-home",
                "HOME": "/tmp/astra-home"
            ],
            directoriesToCreate: directoriesToCreate,
            sandboxReadablePaths: sandboxReadablePaths
        )
        let workspace = ExecutionSandbox.canonicalize(plan.currentDirectory)!
        let readable = ExecutionSandbox.readableRoots(
            plan: plan,
            providerHomeDirectory: "",
            canonicalWorkspace: workspace
        )
        let writable = ExecutionSandbox.writableRoots(
            plan: plan,
            providerHomeDirectory: "",
            canonicalWorkspace: workspace
        )

        #expect(readable.contains("/private/tmp/astra-codex-env-home"))
        #expect(writable.contains("/private/tmp/astra-codex-env-home"))
        #expect(readable.contains("/private/etc/codex"))
        #expect(readable.contains("/etc/codex"))
        #if os(macOS)
        #expect(readable.contains("/Library/Managed Preferences"))
        #expect(readable.contains("/Library/Preferences"))
        #endif
    }

    @Test("Applied sandbox plan preserves protected write-deny paths through rewrite")
    func appliedPlanPreservesProtectedWriteDenyPaths() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }

        let base = fm.temporaryDirectory.appendingPathComponent("astra-rewrite-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("workspace")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let denyPaths = ["\(workspace.path)/.copilot/config.json"]
        let plan = makePlan(
            runtime: .copilotCLI,
            executablePath: "/bin/echo",
            arguments: ["hi"],
            currentDirectory: workspace.path,
            environment: ["HOME": workspace.path],
            sandboxProtectedWriteDenyPaths: denyPaths
        )

        let decision = ExecutionSandbox.decide(
            plan: plan,
            providerHomeDirectory: workspace.path,
            settings: ExecutionSandboxSettings(enforcement: .strict, allowNetwork: true, readScope: .enforce)
        )
        guard case .applied(let wrapped, _) = decision else {
            Issue.record("Expected strict sandbox to apply, got \(decision)")
            return
        }
        // The rewritten/applied plan must carry the protected write-deny paths
        // forward (regression guard: rewrite() once dropped this field).
        #expect(wrapped.sandboxProtectedWriteDenyPaths == denyPaths)
    }

    // MARK: - Decision logic

    @Test("Disabled enforcement skips wrapping")
    func decisionDisabled() {
        let decision = ExecutionSandbox.decide(
            plan: makePlan(),
            providerHomeDirectory: "",
            settings: ExecutionSandboxSettings(enforcement: .off)
        )
        #expect(decision == .skipped(reason: "disabled"))
    }

    @Test("Self-sandboxing runtimes are excluded by default")
    func decisionExcludedRuntime() {
        let decision = ExecutionSandbox.decide(
            plan: makePlan(runtime: .codexCLI),
            providerHomeDirectory: "",
            settings: ExecutionSandboxSettings(enforcement: .strict)
        )
        #expect(decision == .skipped(reason: "runtime_excluded"))
    }

    @Test("Strict enforcement fails closed when there is no execution path")
    func decisionFailClosed() {
        let decision = ExecutionSandbox.decide(
            plan: makePlan(currentDirectory: ""),
            providerHomeDirectory: "",
            settings: ExecutionSandboxSettings(enforcement: .strict)
        )
        #expect(decision == .failClosed(reason: "no_execution_path"))
    }

    @Test("Browser bridge launch block fails closed when provider lacks browser control transport")
    func browserBridgeLaunchBlockFailsClosedWhenProviderLacksBrowserControlTransport() throws {
        let plan = makePlan(
            runtime: .copilotCLI,
            environment: ["ASTRA_BROWSER_URL": "http://127.0.0.1:49152"],
            commandPlannedFields: [
                "browser_bridge_shell_tool_supported": "false",
                "browser_bridge_launch_block_reason": "provider_missing_browser_control_tool"
            ]
        )

        let result = try #require(BrowserBridgeRuntimeLaunchGuard.launchBlock(for: plan))

        #expect(result.exitCode == -1)
        #expect(result.runtimeStopReason == "provider_missing_browser_control_tool")
        #expect(result.runtimeStopMessage?.contains("cannot access a browser-control transport") == true)
    }

    @Test("Browser bridge launch block allows provider native MCP browser tool")
    func browserBridgeLaunchBlockAllowsProviderNativeMCPBrowserTool() {
        let plan = makePlan(
            runtime: .copilotCLI,
            environment: ["ASTRA_BROWSER_URL": "http://127.0.0.1:49152"],
            commandPlannedFields: [
                "browser_bridge_shell_tool_supported": "false",
                "browser_bridge_mcp_tool_supported": "true",
                "browser_bridge_launch_block_reason": "none"
            ]
        )

        #expect(BrowserBridgeRuntimeLaunchGuard.launchBlock(for: plan) == nil)
    }

    @Test("Host-control launch block fails closed when provider cannot attach MCP server")
    func hostControlLaunchBlockFailsClosedWhenProviderCannotAttachMCPServer() throws {
        let plan = makePlan(
            runtime: .copilotCLI,
            commandPlannedFields: [
                "host_control_plane_launch_block_reason": "host_control_plane_unsupported_runtime",
                "host_control_plane_unsupported_detail": "GitHub Copilot CLI does not support --additional-mcp-config."
            ]
        )

        let result = try #require(HostControlPlaneRuntimeLaunchGuard.launchBlock(for: plan))

        #expect(result.exitCode == -1)
        #expect(result.runtimeStopReason == "host_control_plane_unsupported_runtime")
        #expect(result.runtimeStopMessage?.contains("additional-mcp-config") == true)
    }

    @Test("Best-effort enforcement falls back when there is no execution path")
    func decisionFallback() {
        let decision = ExecutionSandbox.decide(
            plan: makePlan(currentDirectory: ""),
            providerHomeDirectory: "",
            settings: ExecutionSandboxSettings(enforcement: .bestEffort)
        )
        #expect(decision == .fallback(reason: "no_execution_path"))
    }

    @Test("Applied decision rewrites the plan to launch via sandbox-exec")
    func decisionApplied() {
        guard FileManager.default.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let plan = makePlan(arguments: ["--print", "do work"])
        let decision = ExecutionSandbox.decide(
            plan: plan,
            providerHomeDirectory: "",
            settings: ExecutionSandboxSettings(enforcement: .bestEffort)
        )
        guard case .applied(let wrapped, let roots) = decision else {
            Issue.record("Expected .applied, got \(decision)")
            return
        }
        #expect(wrapped.executablePath == ExecutionSandbox.sandboxExecPath)
        #expect(wrapped.currentDirectory == plan.currentDirectory)
        // The wrapped environment is the plan's, plus a pinned DEVELOPER_DIR so the
        // sandboxed toolchain shims resolve deterministically. The plan set no
        // DEVELOPER_DIR, so the only addition (if any) is the resolved toolchain dir.
        let expectedEnvironment = plan.environment.merging(
            ExecutionSandbox.developerDirectoryEnvironment(plan: plan)
        ) { current, _ in current }
        #expect(wrapped.environment == expectedEnvironment)
        #expect(wrapped.environment["HOME"] == plan.environment["HOME"])
        #expect(wrapped.runtime == plan.runtime)
        // Original executable + args preserved at the tail.
        #expect(wrapped.arguments.contains(plan.executablePath))
        if let execIndex = wrapped.arguments.firstIndex(of: plan.executablePath) {
            #expect(Array(wrapped.arguments[execIndex...]) == [plan.executablePath, "--print", "do work"])
        }
        #expect(!roots.isEmpty)
    }

    @Test("Strict decision emits an enforced read-scope profile")
    func decisionStrictEmitsReadScopeProfile() {
        guard FileManager.default.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let decision = ExecutionSandbox.decide(
            plan: makePlan(arguments: ["--print", "do work"]),
            providerHomeDirectory: "",
            settings: ExecutionSandboxSettings(enforcement: .strict)
        )
        guard case .applied(let wrapped, _) = decision else {
            Issue.record("Expected .applied, got \(decision)")
            return
        }
        let profile = wrapped.arguments[1]
        #expect(profile.contains("(deny file-read*)"))
        #expect(profile.contains("READ_ROOT_0"))
        #expect(!profile.contains("(debug deny file-read*)"))
        #expect(wrapped.arguments.contains { $0.hasPrefix("READ_ROOT_0=") })
    }

    @Test("Audit decision emits a non-enforcing read-scope profile")
    func decisionAuditEmitsDebugReadScopeProfile() {
        guard FileManager.default.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let decision = ExecutionSandbox.decide(
            plan: makePlan(arguments: ["--print", "do work"]),
            providerHomeDirectory: "",
            settings: ExecutionSandboxSettings(enforcement: .bestEffort, readScope: .audit)
        )
        guard case .applied(let wrapped, _) = decision else {
            Issue.record("Expected .applied, got \(decision)")
            return
        }
        let profile = wrapped.arguments[1]
        #expect(profile.contains("(debug deny file-read*)"))
        #expect(profile.contains("(deny file-write*)"))
        #expect(wrapped.arguments.contains { $0.hasPrefix("READ_ROOT_0=") })
    }

    @Test("Best-effort audit wraps providers with hard denies for privacy-sensitive reads")
    func decisionBestEffortIncludesProtectedReadDenyRoots() {
        guard FileManager.default.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let decision = ExecutionSandbox.decide(
            plan: makePlan(arguments: ["--print", "do work"]),
            providerHomeDirectory: "",
            settings: ExecutionSandboxSettings(enforcement: .bestEffort, readScope: .audit)
        )
        guard case .applied(let wrapped, _) = decision else {
            Issue.record("Expected .applied, got \(decision)")
            return
        }

        let profile = wrapped.arguments[1]
        #expect(profile.contains("(debug deny file-read*)"))
        #expect(profile.contains("(deny file-read*"))
        #expect(profile.contains("(subpath (param \"PROTECTED_READ_ROOT_0\"))"))
        #expect(wrapped.arguments.contains { $0.hasPrefix("PROTECTED_READ_ROOT_") && $0.contains("/Music") })
        #expect(wrapped.arguments.contains { $0.hasPrefix("PROTECTED_READ_ROOT_") && $0.contains("/Pictures") })
        #expect(wrapped.arguments.contains { $0.hasPrefix("PROTECTED_READ_ROOT_") && $0.contains("/Volumes") })
        #expect(wrapped.arguments.contains { $0.hasPrefix("PROTECTED_READ_ROOT_") && $0.contains("/Network") })
    }

    // MARK: - Persisted settings resolution

    @Test("current() honors enforcement, network, and layering defaults")
    func currentSettingsResolution() {
        let suiteName = "astra-sandbox-settings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Unset defaults: best effort, network allowed, no native layering.
        let base = ExecutionSandboxSettings.current(permissionPolicy: .restricted, defaults: defaults)
        #expect(base.enforcement == .bestEffort)
        #expect(base.allowNetwork == true)
        #expect(base.readScope == .audit)
        #expect(base.shouldWrap(runtime: .claudeCode))
        #expect(base.shouldWrap(runtime: .copilotCLI))
        #expect(base.shouldWrap(runtime: .openCodeCLI))
        #expect(!base.shouldWrap(runtime: .codexCLI))

        // Auto keeps best-effort but includes providers that bypass their own
        // sandbox in that mode whenever ASTRA sandboxing is enabled.
        let auto = ExecutionSandboxSettings.current(permissionPolicy: .autonomous, defaults: defaults)
        #expect(auto.enforcement == .bestEffort)
        #expect(auto.readScope == .audit)
        #expect(auto.shouldWrap(runtime: .codexCLI))
        #expect(auto.shouldWrap(runtime: .cursorCLI))
        #expect(auto.shouldWrap(runtime: .antigravityCLI))
        #expect(auto.shouldWrap(runtime: .openCodeCLI))
        #expect(auto.shouldWrap(runtime: .claudeCode))
        #expect(auto.shouldWrap(runtime: .copilotCLI))

        // Offline + layering over self-sandboxing providers.
        defaults.set(ExecutionSandboxEnforcement.strict.rawValue, forKey: AppStorageKeys.sandboxEnforcement)
        defaults.set(false, forKey: AppStorageKeys.sandboxAllowNetwork)
        defaults.set(true, forKey: AppStorageKeys.sandboxLayerNativeProviders)
        let custom = ExecutionSandboxSettings.current(permissionPolicy: .restricted, defaults: defaults)
        #expect(custom.enforcement == .strict)
        #expect(custom.allowNetwork == false)
        #expect(custom.readScope == .enforce)
        #expect(custom.shouldWrap(runtime: .claudeCode))
        #expect(custom.shouldWrap(runtime: .codexCLI))
        #expect(custom.shouldWrap(runtime: .cursorCLI))
        #expect(custom.shouldWrap(runtime: .antigravityCLI))
        #expect(custom.shouldWrap(runtime: .openCodeCLI))

        // Off disables wrapping for every runtime, independent of provider mode.
        defaults.set(ExecutionSandboxEnforcement.off.rawValue, forKey: AppStorageKeys.sandboxEnforcement)
        let off = ExecutionSandboxSettings.current(permissionPolicy: .restricted, defaults: defaults)
        #expect(off.enforcement == .off)
        #expect(off.readScope == .open)
        #expect(!off.shouldWrap(runtime: .claudeCode))
        #expect(!off.shouldWrap(runtime: .codexCLI))
        #expect(!off.shouldWrap(runtime: .openCodeCLI))
    }

    @Test("Offline settings produce a network-denying profile via decide")
    func offlineDecisionProducesNetworkDeny() {
        guard FileManager.default.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let decision = ExecutionSandbox.decide(
            plan: makePlan(),
            providerHomeDirectory: "",
            settings: ExecutionSandboxSettings(enforcement: .bestEffort, allowNetwork: false)
        )
        guard case .applied(let wrapped, _) = decision else {
            Issue.record("Expected .applied, got \(decision)")
            return
        }
        // The profile is the argument right after "-p".
        let profileIndex = wrapped.arguments.firstIndex(of: "-p").map { $0 + 1 }
        #expect(profileIndex != nil)
        if let profileIndex {
            #expect(wrapped.arguments[profileIndex].contains("(deny network*)"))
        }
    }

    // MARK: - Integration: real kernel boundary

    @Test("Seatbelt confines writes to the workspace and blocks escapes")
    func seatbeltEnforcesWriteBoundary() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }

        let base = fm.temporaryDirectory.appendingPathComponent("astra-sandbox-test-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("workspace")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        // Only the workspace is writable. `base` (its parent) deliberately is not.
        let workspaceRoot = ExecutionSandbox.canonicalize(workspace.path)!
        let profile = ExecutionSandbox.makeProfile(writableRootCount: 1, allowNetwork: true)

        let insidePath = workspace.appendingPathComponent("inside.txt").path
        let outsidePath = base.appendingPathComponent("outside.txt").path

        func runConfinedShell(_ script: String) -> Int32 {
            let args = ExecutionSandbox.makeArguments(
                profile: profile,
                writableRoots: [workspaceRoot],
                executablePath: "/bin/sh",
                arguments: ["-c", script]
            )
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ExecutionSandbox.sandboxExecPath)
            process.arguments = args
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                Issue.record("Failed to launch sandbox-exec: \(error)")
                return -1
            }
            process.waitUntilExit()
            return process.terminationStatus
        }

        // This profile uses the open read scope, so outside reads stay allowed.
        #expect(runConfinedShell("cat /etc/hosts > /dev/null") == 0)

        // Write inside the workspace succeeds.
        let insideStatus = runConfinedShell("printf astra > '\(insidePath)'")
        #expect(insideStatus == 0)
        #expect(fm.fileExists(atPath: insidePath))

        // Write outside the workspace is blocked by the kernel.
        let outsideStatus = runConfinedShell("printf escape > '\(outsidePath)'")
        #expect(outsideStatus != 0)
        #expect(!fm.fileExists(atPath: outsidePath))
    }

    // MARK: - Decision: unsafe / unavailable branches

    @Test("An overly broad workspace root is refused, not wrapped into a no-op sandbox")
    func decisionUnsafeWorkspaceRoot() {
        // `/` and top-level system roots would make most of the filesystem
        // writable; decide() must refuse them (the over-broad-root guard) rather
        // than emit .applied with ROOT_0=/.
        for broad in ["/", "/usr", "/Users", "/System", "/private/tmp"] {
            #expect(ExecutionSandbox.isOverlyBroadRoot(broad))

            let strict = ExecutionSandbox.decide(
                plan: makePlan(currentDirectory: broad),
                providerHomeDirectory: "",
                settings: ExecutionSandboxSettings(enforcement: .strict)
            )
            #expect(strict == .failClosed(reason: "unsafe_execution_path"))

            let best = ExecutionSandbox.decide(
                plan: makePlan(currentDirectory: broad),
                providerHomeDirectory: "",
                settings: ExecutionSandboxSettings(enforcement: .bestEffort)
            )
            #expect(best == .fallback(reason: "unsafe_execution_path"))
        }
        // A normal deep workspace is NOT considered broad.
        #expect(!ExecutionSandbox.isOverlyBroadRoot("/private/tmp/astra-workspace"))
    }

    @Test("Missing sandbox-exec fails closed under strict, falls back under best-effort")
    func decisionSandboxExecMissing() {
        let absent = StubExecutableFileManager(executableExists: false)

        let strict = ExecutionSandbox.decide(
            plan: makePlan(),
            providerHomeDirectory: "",
            settings: ExecutionSandboxSettings(enforcement: .strict),
            fileManager: absent
        )
        #expect(strict == .failClosed(reason: "sandbox_exec_missing"))

        let best = ExecutionSandbox.decide(
            plan: makePlan(),
            providerHomeDirectory: "",
            settings: ExecutionSandboxSettings(enforcement: .bestEffort),
            fileManager: absent
        )
        #expect(best == .fallback(reason: "sandbox_exec_missing"))
    }

    @Test("Every unavailable reason maps strict->failClosed and best-effort->fallback")
    func unavailableMappingAllReasons() {
        // no_execution_path: empty workspace.
        let emptyWorkspace = makePlan(currentDirectory: "")
        // unsafe_execution_path: root workspace.
        let broadWorkspace = makePlan(currentDirectory: "/")
        // sandbox_exec_missing: valid workspace but no sandbox-exec.
        let absent = StubExecutableFileManager(executableExists: false)

        let cases: [(reason: String, plan: AgentRuntimeProcessLaunchPlan, fm: FileManager)] = [
            ("no_execution_path", emptyWorkspace, .default),
            ("unsafe_execution_path", broadWorkspace, .default),
            ("sandbox_exec_missing", makePlan(), absent)
        ]

        for testCase in cases {
            let strict = ExecutionSandbox.decide(
                plan: testCase.plan,
                providerHomeDirectory: "",
                settings: ExecutionSandboxSettings(enforcement: .strict),
                fileManager: testCase.fm
            )
            #expect(strict == .failClosed(reason: testCase.reason))

            let best = ExecutionSandbox.decide(
                plan: testCase.plan,
                providerHomeDirectory: "",
                settings: ExecutionSandboxSettings(enforcement: .bestEffort),
                fileManager: testCase.fm
            )
            #expect(best == .fallback(reason: testCase.reason))
        }
    }

    // MARK: - Runner: decision -> launch outcome mapping

    @Test("Runner blocks the run on failClosed and never falls through to running unconfined")
    func runnerSandboxOutcomeMapping() {
        let original = makePlan()
        let wrapped = makePlan(executablePath: ExecutionSandbox.sandboxExecPath)

        // applied -> run the wrapped (sandbox-exec) plan.
        if case .plan(let p) = AgentRuntimeProcessRunner.sandboxOutcome(
            for: .applied(plan: wrapped, writableRoots: ["/private/tmp/x"]),
            originalPlan: original
        ) {
            #expect(p.executablePath == ExecutionSandbox.sandboxExecPath)
        } else {
            Issue.record("applied should map to .plan(wrapped)")
        }

        // skipped / fallback -> run the ORIGINAL plan unchanged (unconfined).
        for decision: ExecutionSandboxDecision in [.skipped(reason: "disabled"), .fallback(reason: "x")] {
            if case .plan(let p) = AgentRuntimeProcessRunner.sandboxOutcome(for: decision, originalPlan: original) {
                #expect(p.executablePath == original.executablePath)
            } else {
                Issue.record("\(decision) should map to .plan(original)")
            }
        }

        // failClosed -> BLOCK: a fail-closed AgentProcessResult, never a plan.
        if case .blocked(let result) = AgentRuntimeProcessRunner.sandboxOutcome(
            for: .failClosed(reason: "sandbox_exec_missing"),
            originalPlan: original
        ) {
            #expect(result.exitCode == -1)
            #expect(result.runtimeStopReason == "sandbox_unavailable")
        } else {
            Issue.record("failClosed MUST map to .blocked, never .plan — a regression here runs unconfined")
        }
    }

    // MARK: - Integration: real kernel boundary, hardened cases

    @Test("Seatbelt confines a workspace path containing spaces, quotes, and parens")
    func seatbeltConfinesNastyPath() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }

        // A real workspace whose name would break a naively-interpolated profile.
        // This is the value flowing through `-D ROOT_0=...`; the test proves the
        // KERNEL actually honors it, not just that the arg vector contains it.
        let base = fm.temporaryDirectory.appendingPathComponent("astra-sbx-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("weird (dir) \"q\"")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let root = ExecutionSandbox.canonicalize(workspace.path)!
        let profile = ExecutionSandbox.makeProfile(writableRootCount: 1, allowNetwork: true)
        let insidePath = workspace.appendingPathComponent("inside.txt").path
        let outsidePath = base.appendingPathComponent("outside.txt").path

        let insideStatus = runConfined(profile: profile, writableRoots: [root], script: "printf astra > '\(insidePath)'")
        #expect(insideStatus == 0)
        #expect(fm.fileExists(atPath: insidePath))

        let outsideStatus = runConfined(profile: profile, writableRoots: [root], script: "printf escape > '\(outsidePath)'")
        #expect(outsideStatus != 0)
        #expect(!fm.fileExists(atPath: outsidePath))
    }

    @Test("Seatbelt blocks writes through a symlink that escapes the workspace")
    func seatbeltBlocksSymlinkEscape() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }

        let base = fm.temporaryDirectory.appendingPathComponent("astra-sbx-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("workspace")
        let outside = base.appendingPathComponent("outside")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        // A symlink INSIDE the writable workspace pointing OUT of every root.
        let link = workspace.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)

        let root = ExecutionSandbox.canonicalize(workspace.path)!
        let profile = ExecutionSandbox.makeProfile(writableRootCount: 1, allowNetwork: true)
        let escapedPath = link.appendingPathComponent("escaped.txt").path
        let realEscapedPath = outside.appendingPathComponent("escaped.txt").path

        // The kernel resolves the real path (outside) and must deny the write.
        let status = runConfined(profile: profile, writableRoots: [root], script: "printf pwned > '\(escapedPath)'")
        #expect(status != 0)
        #expect(!fm.fileExists(atPath: realEscapedPath))
    }

    @Test("Seatbelt blocks unlink and chmod of files outside the workspace")
    func seatbeltBlocksAdditionalEscapePrimitives() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }

        let base = fm.temporaryDirectory.appendingPathComponent("astra-sbx-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("workspace")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let outsideFile = base.appendingPathComponent("victim.txt")
        try "keep".write(to: outsideFile, atomically: true, encoding: .utf8)

        let root = ExecutionSandbox.canonicalize(workspace.path)!
        let profile = ExecutionSandbox.makeProfile(writableRootCount: 1, allowNetwork: true)

        // unlink (file-write-unlink) outside the allowlist is denied.
        let rmStatus = runConfined(profile: profile, writableRoots: [root], script: "rm -f '\(outsideFile.path)'")
        #expect(rmStatus != 0)
        #expect(fm.fileExists(atPath: outsideFile.path))

        // chmod (file-write-mode) outside the allowlist is denied.
        let chmodStatus = runConfined(profile: profile, writableRoots: [root], script: "chmod 777 '\(outsideFile.path)'")
        #expect(chmodStatus != 0)
    }

    @Test("Offline profile blocks an outbound connection that the online profile allows")
    func seatbeltOfflineProfileBlocksNetwork() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath),
              fm.isExecutableFile(atPath: "/bin/bash") else { return }

        // A loopback listener we control, so the connect target is real and the
        // only variable is the sandbox profile.
        guard let listener = makeLoopbackListener() else { return }
        defer { close(listener.fd) }

        let base = fm.temporaryDirectory.appendingPathComponent("astra-sbx-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let root = ExecutionSandbox.canonicalize(base.path)!

        // bash /dev/tcp triggers a real network-outbound operation.
        let connect = "exec 3<>/dev/tcp/127.0.0.1/\(listener.port)"
        func runConnect(allowNetwork: Bool) -> Int32 {
            let profile = ExecutionSandbox.makeProfile(writableRootCount: 1, allowNetwork: allowNetwork)
            return runConfined(profile: profile, writableRoots: [root], executablePath: "/bin/bash", script: connect)
        }

        // Establish a baseline: if the online connect doesn't succeed (e.g. this
        // bash lacks /dev/tcp), the mechanism is unavailable — skip rather than
        // assert a flaky result.
        guard runConnect(allowNetwork: true) == 0 else { return }

        // With (deny network*) the same connect must be blocked by the kernel.
        #expect(runConnect(allowNetwork: false) != 0)
    }

    @Test("Decide()'s own assembled plan, run through the kernel, confines writes (single + multi root)")
    func seatbeltAppliedPlanFromDecideEnforcesBoundary() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }

        let base = fm.temporaryDirectory.appendingPathComponent("astra-sbx-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("workspace")
        let taskDir = base.appendingPathComponent("taskdir")   // a second root via directoriesToCreate
        let denied = base.appendingPathComponent("denied")     // not in any root
        for dir in [workspace, taskDir, denied] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? fm.removeItem(at: base) }

        // Build the wrapped plan via the REAL decide() path (not a hand-built
        // profile), so this proves the assembled `-p`/`-D` argument vector works.
        func wrappedPlan(script: String) -> AgentRuntimeProcessLaunchPlan? {
            let plan = makePlan(
                executablePath: "/bin/sh",
                arguments: ["-c", script],
                currentDirectory: workspace.path,
                environment: ["HOME": base.appendingPathComponent("home").path],
                directoriesToCreate: [taskDir.path]
            )
            guard case .applied(let wrapped, _) = ExecutionSandbox.decide(
                plan: plan,
                providerHomeDirectory: "",
                settings: ExecutionSandboxSettings(enforcement: .bestEffort)
            ) else { return nil }
            return wrapped
        }

        let wsFile = workspace.appendingPathComponent("a.txt").path
        let taskFile = taskDir.appendingPathComponent("b.txt").path
        let deniedFile = denied.appendingPathComponent("c.txt").path

        guard let wsPlan = wrappedPlan(script: "printf x > '\(wsFile)'"),
              let taskPlan = wrappedPlan(script: "printf x > '\(taskFile)'"),
              let deniedPlan = wrappedPlan(script: "printf x > '\(deniedFile)'") else {
            Issue.record("decide() should return .applied")
            return
        }

        #expect(runWrappedPlan(wsPlan) == 0)
        #expect(fm.fileExists(atPath: wsFile))
        #expect(runWrappedPlan(taskPlan) == 0)
        #expect(fm.fileExists(atPath: taskFile))
        #expect(runWrappedPlan(deniedPlan) != 0)
        #expect(!fm.fileExists(atPath: deniedFile))
    }

    @Test("/dev stays writable under the profile (provider shells need null/pty devices)")
    func seatbeltAllowsDevNull() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let base = fm.temporaryDirectory.appendingPathComponent("astra-sbx-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let root = ExecutionSandbox.canonicalize(base.path)!
        let profile = ExecutionSandbox.makeProfile(writableRootCount: 1, allowNetwork: true)
        #expect(runConfined(profile: profile, writableRoots: [root], script: "printf x > /dev/null") == 0)
    }

    @Test("Open read scope leaves outside reads allowed while writes stay confined")
    func openReadScopeLeavesOutsideReadsAllowed() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let base = fm.temporaryDirectory.appendingPathComponent("astra-sbx-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("workspace")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        // Open read scope preserves the original write-only sandbox behavior:
        // reads stay broad, while writes remain confined by the writable roots.
        let secret = base.appendingPathComponent("secret.txt")
        try "topsecret".write(to: secret, atomically: true, encoding: .utf8)

        let root = ExecutionSandbox.canonicalize(workspace.path)!
        let profile = ExecutionSandbox.makeProfile(
            writableRootCount: 1,
            allowNetwork: true,
            readScope: .open
        )
        // Capture stdout and assert the secret's content came through, proving the
        // open profile is still the compatibility escape hatch.
        let result = runConfinedCapturingStdout(profile: profile, writableRoots: [root], script: "cat '\(secret.path)'")
        #expect(result.status == 0)
        #expect(result.stdout == "topsecret")
    }

    @Test("Open read scope still blocks protected media-like roots unless explicitly granted")
    func openReadScopeBlocksProtectedReadRoots() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let base = fm.temporaryDirectory.appendingPathComponent("astra-sbx-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("workspace")
        let protectedRoot = base.appendingPathComponent("Music")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        try fm.createDirectory(at: protectedRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let secret = protectedRoot.appendingPathComponent("library.txt")
        try "media".write(to: secret, atomically: true, encoding: .utf8)

        let workspaceRoot = ExecutionSandbox.canonicalize(workspace.path)!
        let protectedReadRoot = ExecutionSandbox.canonicalize(protectedRoot.path)!
        let secretPath = ExecutionSandbox.canonicalize(secret.path) ?? secret.path
        let profile = ExecutionSandbox.makeProfile(
            writableRootCount: 1,
            protectedReadRootCount: 1,
            allowNetwork: true,
            readScope: .open
        )

        let denied = runConfinedCapturingStdout(
            profile: profile,
            writableRoots: [workspaceRoot],
            protectedReadRoots: [protectedReadRoot],
            executablePath: "/bin/cat",
            arguments: [secretPath]
        )
        #expect(denied.status != 0)
        #expect(denied.stdout.isEmpty)
    }

    @Test("Protected read roots can be read when the protected subpath is explicit")
    func protectedReadRootsAllowExplicitSubpath() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let base = fm.temporaryDirectory.appendingPathComponent("astra-sbx-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("workspace")
        let protectedRoot = base.appendingPathComponent("Pictures")
        let explicitInput = protectedRoot.appendingPathComponent("Selected")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        try fm.createDirectory(at: explicitInput, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let selected = explicitInput.appendingPathComponent("photo.txt")
        try "photo".write(to: selected, atomically: true, encoding: .utf8)

        let workspaceRoot = ExecutionSandbox.canonicalize(workspace.path)!
        let protectedReadRoot = ExecutionSandbox.canonicalize(protectedRoot.path)!
        let explicitRoot = ExecutionSandbox.canonicalize(explicitInput.path)!
        let selectedPath = ExecutionSandbox.canonicalize(selected.path) ?? selected.path
        let profile = ExecutionSandbox.makeProfile(
            writableRootCount: 1,
            protectedReadRootCount: 1,
            explicitProtectedReadAllowRootCount: 1,
            allowNetwork: true,
            readScope: .open
        )

        let allowed = runConfinedCapturingStdout(
            profile: profile,
            writableRoots: [workspaceRoot],
            protectedReadRoots: [protectedReadRoot],
            explicitProtectedReadAllowRoots: [explicitRoot],
            executablePath: "/bin/cat",
            arguments: [selectedPath]
        )
        #expect(allowed.status == 0)
        #expect(allowed.stdout == "photo")
    }

    @Test("Strict read scope blocks reads outside readable roots and allows workspace reads")
    func strictReadScopeBlocksOutsideReads() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let base = fm.temporaryDirectory.appendingPathComponent("astra-sbx-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("workspace")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let inside = workspace.appendingPathComponent("inside.txt")
        let outside = base.appendingPathComponent("outside.txt")
        try "inside".write(to: inside, atomically: true, encoding: .utf8)
        try "outside".write(to: outside, atomically: true, encoding: .utf8)

        let root = ExecutionSandbox.canonicalize(workspace.path)!
        let readableRoots = ([root] + ExecutionSandbox.defaultReadableSystemRoots)
            .compactMap(ExecutionSandbox.canonicalize)
        let profile = ExecutionSandbox.makeProfile(
            writableRootCount: 1,
            readableRootCount: readableRoots.count,
            allowNetwork: true,
            readScope: .enforce
        )

        let insideResult = runConfinedCapturingStdout(
            profile: profile,
            writableRoots: [root],
            readableRoots: readableRoots,
            currentDirectory: workspace,
            executablePath: "/bin/cat",
            arguments: [ExecutionSandbox.canonicalize(inside.path) ?? inside.path]
        )
        #expect(insideResult.status == 0)
        #expect(insideResult.stdout == "inside")

        let outsideResult = runConfinedCapturingStdout(
            profile: profile,
            writableRoots: [root],
            readableRoots: readableRoots,
            currentDirectory: workspace,
            executablePath: "/bin/cat",
            arguments: [ExecutionSandbox.canonicalize(outside.path) ?? outside.path]
        )
        #expect(outsideResult.status != 0)
        #expect(outsideResult.stdout.isEmpty)
    }

    @Test("Strict read scope can execute an explicitly allowed temp script through firmlink spelling")
    func strictReadScopeAllowsFirmlinkedTempExecutable() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let base = fm.temporaryDirectory.appendingPathComponent("astra-sbx-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("workspace")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let script = base.appendingPathComponent("fake-provider")
        let marker = workspace.appendingPathComponent("ran.txt")
        let markerPath = ExecutionSandbox.canonicalize(marker.path) ?? marker.path
        try """
        #!/bin/sh
        printf ran > '\(markerPath)'
        exit 0
        """.write(to: script, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let plan = makePlan(
            runtime: .claudeCode,
            executablePath: script.path,
            currentDirectory: workspace.path,
            environment: [
                "HOME": base.appendingPathComponent("home").path,
                "TMPDIR": base.appendingPathComponent("tmp").path
            ]
        )
        let decision = ExecutionSandbox.decide(
            plan: plan,
            providerHomeDirectory: base.appendingPathComponent("home").path,
            settings: ExecutionSandboxSettings(enforcement: .strict)
        )
        guard case .applied(let wrapped, _) = decision else {
            Issue.record("Expected strict sandbox to apply, got \(decision)")
            return
        }

        #expect(runWrappedPlan(wrapped) == 0)
        #expect((try? String(contentsOf: marker, encoding: .utf8)) == "ran")
    }

    @Test("Audit read scope permits would-deny reads while still blocking writes")
    func auditReadScopeAllowsWouldDenyReadsButBlocksWrites() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let base = fm.temporaryDirectory.appendingPathComponent("astra-sbx-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("workspace")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let outside = base.appendingPathComponent("outside.txt")
        let outsideWrite = base.appendingPathComponent("outside-write.txt")
        try "outside".write(to: outside, atomically: true, encoding: .utf8)

        let root = ExecutionSandbox.canonicalize(workspace.path)!
        let profile = ExecutionSandbox.makeProfile(
            writableRootCount: 1,
            readableRootCount: 1,
            allowNetwork: true,
            readScope: .audit
        )

        let readResult = runConfinedCapturingStdout(
            profile: profile,
            writableRoots: [root],
            readableRoots: [root],
            script: "cat '\(outside.path)'"
        )
        #expect(readResult.status == 0)
        #expect(readResult.stdout == "outside")

        let writeStatus = runConfined(
            profile: profile,
            writableRoots: [root],
            readableRoots: [root],
            script: "printf escape > '\(outsideWrite.path)'"
        )
        #expect(writeStatus != 0)
        #expect(!fm.fileExists(atPath: outsideWrite.path))
    }

    @Test("A workspace reached via a symlink still confines writes correctly")
    func seatbeltSymlinkedWorkspaceWritesSucceed() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let base = fm.temporaryDirectory.appendingPathComponent("astra-sbx-\(UUID().uuidString)")
        let realWorkspace = base.appendingPathComponent("real")
        try fm.createDirectory(at: realWorkspace, withIntermediateDirectories: true)
        let link = base.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: realWorkspace)
        defer { try? fm.removeItem(at: base) }

        // canonicalize resolves the symlink to the real path, which becomes the
        // root; a write via the symlink path must still be allowed.
        let root = ExecutionSandbox.canonicalize(link.path)!
        let profile = ExecutionSandbox.makeProfile(writableRootCount: 1, allowNetwork: true)
        let viaLink = link.appendingPathComponent("f.txt").path
        let real = realWorkspace.appendingPathComponent("f.txt").path
        #expect(runConfined(profile: profile, writableRoots: [root], script: "printf x > '\(viaLink)'") == 0)
        #expect(fm.fileExists(atPath: real))
    }

    // MARK: - Canonicalization edge cases

    @Test("canonicalize rejects relative and newline-bearing paths")
    func canonicalizeRejectsRelativeAndNewline() {
        #expect(ExecutionSandbox.canonicalize("relative/dir") == nil)
        #expect(ExecutionSandbox.canonicalize("./foo") == nil)
        #expect(ExecutionSandbox.canonicalize("foo") == nil)
        #expect(ExecutionSandbox.canonicalize("/private/tmp/a\nb") == nil)
        // An absolute path is still accepted.
        #expect(ExecutionSandbox.canonicalize("/private/tmp/foo") == "/private/tmp/foo")
    }

    @Test("canonicalize collapses .. and strips trailing slashes so a grant can't widen")
    func canonicalizeDotDotAndTrailingSlash() {
        let dotdot = ExecutionSandbox.canonicalize("/private/tmp/ws/../out")
        #expect(dotdot != nil)
        #expect(dotdot?.contains("..") == false)
        #expect(ExecutionSandbox.canonicalize("/private/tmp/foo/")?.hasSuffix("/foo") == true)
    }

    @Test("canonicalize normalizes the /var firmlink (real TMPDIR location) to /private/var")
    func canonicalizeVarFoldersFirmlink() {
        #expect(ExecutionSandbox.canonicalize("/var/folders/ab/cd/T") == "/private/var/folders/ab/cd/T")
    }

    // MARK: - Writable roots edge cases

    @Test("Writable provider state uses explicit provider home first and never falls back to process home")
    func writableRootsEffectiveHomePrecedence() {
        let ws = ExecutionSandbox.canonicalize("/tmp/ws")!
        let planEnvHome = makePlan(environment: ["HOME": "/tmp/envhome"])

        // Provider home wins over env HOME for the config dotdirs.
        let withProvider = ExecutionSandbox.writableRoots(
            plan: planEnvHome, providerHomeDirectory: "/tmp/providerhome", canonicalWorkspace: ws
        )
        #expect(withProvider.contains("/private/tmp/providerhome/.claude"))
        #expect(!withProvider.contains("/private/tmp/envhome/.claude"))

        // Env HOME can provide narrow provider-owned state, but it must not
        // become a writable root itself.
        let envOnly = ExecutionSandbox.writableRoots(
            plan: planEnvHome, providerHomeDirectory: "", canonicalWorkspace: ws
        )
        #expect(envOnly.contains("/private/tmp/envhome/.claude"))
        #expect(!envOnly.contains("/private/tmp/envhome"))
        #expect(!envOnly.contains("/private/tmp/envhome/.cache"))
        #expect(ExecutionSandbox.effectiveHome(plan: planEnvHome, providerHomeDirectory: "") == "/tmp/envhome")

        // No process home fallback when neither is set.
        let planNoHome = makePlan(environment: [:])
        let processHome = ExecutionSandbox.writableRoots(
            plan: planNoHome, providerHomeDirectory: "", canonicalWorkspace: ws
        )
        let processHomeDotClaude = ExecutionSandbox.canonicalize((NSHomeDirectory() as NSString).appendingPathComponent(".claude"))
        if let processHomeDotClaude {
            #expect(!processHome.contains(processHomeDotClaude))
        }
        #expect(ExecutionSandbox.effectiveHome(plan: planNoHome, providerHomeDirectory: "") == "")
    }

    @Test("/private/tmp is always a writable root, even with no TMPDIR set")
    func writableRootsAlwaysIncludesTmp() {
        let ws = ExecutionSandbox.canonicalize("/tmp/ws")!
        let plan = makePlan(environment: ["HOME": "/tmp/h"]) // no TMPDIR
        let roots = ExecutionSandbox.writableRoots(plan: plan, providerHomeDirectory: "", canonicalWorkspace: ws)
        #expect(roots.contains("/private/tmp"))
    }

    @Test("Additional workspace paths (multi-path workspaces) are included in the allowlist")
    func writableRootsIncludeAdditionalWorkspacePaths() {
        let ws = ExecutionSandbox.canonicalize("/tmp/ws-primary")!
        let plan = makePlan(currentDirectory: "/tmp/ws-primary", environment: ["HOME": "/tmp/h"])
        let roots = ExecutionSandbox.writableRoots(
            plan: plan,
            providerHomeDirectory: "",
            additionalWritablePaths: ["/tmp/ws-secondary", "/tmp/inputs/data"],
            canonicalWorkspace: ws
        )
        #expect(roots.contains(ws))
        #expect(roots.contains("/private/tmp/ws-secondary"))
        #expect(roots.contains("/private/tmp/inputs/data"))
    }

    @Test("decide() wraps a multi-path workspace with every path in the writable set")
    func decideIncludesAdditionalWorkspacePaths() {
        guard FileManager.default.isExecutableFile(atPath: ExecutionSandbox.sandboxExecPath) else { return }
        let decision = ExecutionSandbox.decide(
            plan: makePlan(currentDirectory: "/tmp/ws-primary"),
            providerHomeDirectory: "",
            additionalWritablePaths: ["/tmp/ws-secondary"],
            settings: ExecutionSandboxSettings(enforcement: .bestEffort)
        )
        guard case .applied(_, let roots) = decision else {
            Issue.record("Expected .applied, got \(decision)")
            return
        }
        #expect(roots.contains("/private/tmp/ws-primary"))
        #expect(roots.contains("/private/tmp/ws-secondary"))
    }

    @Test("Overly broad roots (e.g. a provider home or TMPDIR of '/') are dropped from the allowlist")
    func writableRootsExcludeOverlyBroadSources() {
        let ws = ExecutionSandbox.canonicalize("/tmp/ws")!
        let plan = makePlan(
            currentDirectory: "/tmp/ws",
            environment: ["HOME": "/tmp/h", "TMPDIR": "/"],          // broad TMPDIR
            directoriesToCreate: ["/", "/usr"]                       // broad dirs-to-create
        )
        let roots = ExecutionSandbox.writableRoots(
            plan: plan,
            providerHomeDirectory: "/",                              // broad provider home
            canonicalWorkspace: ws
        )
        // None of the filesystem-spanning roots leak in...
        #expect(!roots.contains("/"))
        #expect(!roots.contains("/usr"))
        #expect(!roots.contains("/private/var"))
        #expect(roots.allSatisfy { !ExecutionSandbox.isForbiddenWritableRoot($0) })
        // ...but the legitimate workspace and the shared temp root remain.
        #expect(roots.contains(ws))
        #expect(roots.contains("/private/tmp"))
        // A provider home of "/" yields no junk "/.claude" top-level roots.
        #expect(!roots.contains("/.claude"))
    }

    @Test("directoriesToCreate entries become writable roots even when outside the workspace")
    func writableRootsDirectoriesToCreate() {
        let ws = ExecutionSandbox.canonicalize("/tmp/ws")!
        let plan = makePlan(
            currentDirectory: "/tmp/ws",
            environment: ["HOME": "/tmp/h"],
            directoriesToCreate: ["/tmp/other/task"]
        )
        let roots = ExecutionSandbox.writableRoots(plan: plan, providerHomeDirectory: "", canonicalWorkspace: ws)
        #expect(roots.contains("/private/tmp/other/task"))
    }

    // MARK: - Profile edge cases

    @Test("makeProfile(0) is a valid all-writes-denied profile with only the /dev allow")
    func profileZeroRoots() {
        let profile = ExecutionSandbox.makeProfile(writableRootCount: 0, allowNetwork: true)
        #expect(profile.contains("(deny file-write*)"))
        #expect(!profile.contains("ROOT_0"))
        #expect(profile.contains("(subpath \"/dev\")"))
    }

    // MARK: - Settings resolution edge cases

    private func freshDefaults() -> (UserDefaults, String) {
        let suiteName = "astra-sandbox-\(UUID().uuidString)"
        return (UserDefaults(suiteName: suiteName)!, suiteName)
    }

    @Test("Strict stays strict under autonomous (escalation is a no-op when already strict)")
    func settingsStrictAutonomousNoOp() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ExecutionSandboxEnforcement.strict.rawValue, forKey: AppStorageKeys.sandboxEnforcement)
        let resolved = ExecutionSandboxSettings.current(permissionPolicy: .autonomous, defaults: defaults)
        #expect(resolved.enforcement == .strict)
    }

    @Test("Autonomous honors explicit sandbox Off")
    func autonomousHonorsExplicitOff() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ExecutionSandboxEnforcement.off.rawValue, forKey: AppStorageKeys.sandboxEnforcement)

        // Non-autonomous honors the user's explicit Off (no wrapping).
        let restricted = ExecutionSandboxSettings.current(permissionPolicy: .restricted, defaults: defaults)
        #expect(restricted.enforcement == .off)
        #expect(!restricted.shouldWrap(runtime: .claudeCode))

        let auto = ExecutionSandboxSettings.current(permissionPolicy: .autonomous, defaults: defaults)
        #expect(auto.enforcement == .off)
        #expect(auto.readScope == .open)
        #expect(!auto.shouldWrap(runtime: .claudeCode))
        #expect(!auto.shouldWrap(runtime: .codexCLI))
        #expect(!auto.shouldWrap(runtime: .cursorCLI))
        #expect(!auto.shouldWrap(runtime: .antigravityCLI))
        #expect(!auto.shouldWrap(runtime: .openCodeCLI))
    }

    @Test("Sandbox resolution preserves stored Off in Auto")
    func sandboxResolutionPreservesAutonomousOff() {
        let resolution = ExecutionSandboxSettings.resolve(
            permissionPolicy: .autonomous,
            storedEnforcement: .off,
            storedAllowNetwork: false,
            storedLayerNativeProviders: false,
            storedReadScope: .open
        )

        #expect(resolution.storedEnforcement == .off)
        #expect(resolution.effectiveSettings.enforcement == .off)
        #expect(resolution.effectiveSettings.readScope == .open)
        #expect(resolution.effectiveSettings.allowNetwork)
        #expect(resolution.reason == nil)
        #expect(resolution.effectiveSummary.contains("Effective: Off"))
    }

    @Test("Sandbox resolution keeps stored Off effective for non-Auto runs")
    func sandboxResolutionKeepsRestrictedOff() {
        let resolution = ExecutionSandboxSettings.resolve(
            permissionPolicy: .restricted,
            storedEnforcement: .off,
            storedAllowNetwork: false,
            storedLayerNativeProviders: false,
            storedReadScope: .audit
        )

        #expect(resolution.storedEnforcement == .off)
        #expect(resolution.effectiveSettings.enforcement == .off)
        #expect(resolution.effectiveSettings.readScope == .open)
        #expect(resolution.reason == nil)
    }

    @Test("shouldWrap matrix: only no-native-sandbox runtimes wrap, and never when off")
    func settingsShouldWrapMatrix() {
        let all: [AgentRuntimeID] = AgentRuntimeAdapterRegistry.runtimeIDs
        let wrappedByDefault: Set<AgentRuntimeID> = ExecutionSandboxSettings.defaultWrappedRuntimes
        for enforcement in [ExecutionSandboxEnforcement.off, .bestEffort, .strict] {
            let settings = ExecutionSandboxSettings(enforcement: enforcement) // no layering
            for runtime in all {
                let expected = enforcement != .off && wrappedByDefault.contains(runtime)
                #expect(settings.shouldWrap(runtime: runtime) == expected)
            }
        }
    }

    @Test("allowNetwork: explicit Bool honored; corrupt non-Bool fails open to network-on")
    func settingsAllowNetworkResolution() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(true, forKey: AppStorageKeys.sandboxAllowNetwork)
        #expect(ExecutionSandboxSettings.current(permissionPolicy: .restricted, defaults: defaults).allowNetwork == true)

        defaults.set(false, forKey: AppStorageKeys.sandboxAllowNetwork)
        #expect(ExecutionSandboxSettings.current(permissionPolicy: .restricted, defaults: defaults).allowNetwork == false)

        // A corrupt/legacy non-Bool value fails open (network on) rather than
        // silently severing the CLI's model API.
        defaults.set("false", forKey: AppStorageKeys.sandboxAllowNetwork)
        #expect(ExecutionSandboxSettings.current(permissionPolicy: .restricted, defaults: defaults).allowNetwork == true)
    }

    @Test("Layering toggle alone extends wrapped runtimes without changing enforcement/network")
    func settingsLayeringOnlyIsolated() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AppStorageKeys.sandboxLayerNativeProviders)
        let resolved = ExecutionSandboxSettings.current(permissionPolicy: .restricted, defaults: defaults)
        #expect(resolved.enforcement == .bestEffort)
        #expect(resolved.allowNetwork == true)
        #expect(resolved.shouldWrap(runtime: .claudeCode))
        #expect(resolved.shouldWrap(runtime: .codexCLI))
        #expect(resolved.shouldWrap(runtime: .cursorCLI))
        #expect(resolved.shouldWrap(runtime: .antigravityCLI))
    }

    @Test("Sandbox default constants and current() resolution match documented values")
    func settingsDefaultsMatchDocumentedValues() {
        // Assert against independent LITERALS (not the constants themselves), so
        // these are non-circular: changing a constant, OR changing current() to
        // stop using it, trips this. SettingsView's @AppStorage declarations derive
        // from these same constants, so pinning the constants pins the UI defaults.
        #expect(ExecutionSandboxSettings.defaultEnforcement == .bestEffort)
        #expect(ExecutionSandboxSettings.defaultAllowNetwork == true)
        #expect(ExecutionSandboxSettings.defaultLayerNativeProviders == false)

        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let resolved = ExecutionSandboxSettings.current(permissionPolicy: .restricted, defaults: defaults)
        #expect(resolved.enforcement == .bestEffort)
        #expect(resolved.allowNetwork == true)
        #expect(!resolved.shouldWrap(runtime: .codexCLI)) // layering off by default
    }

    // MARK: - Confined-process helper

    /// Launches `executablePath` under `sandbox-exec` with the given profile and
    /// writable roots, returning the termination status. Output is discarded.
    private func runConfined(
        profile: String,
        writableRoots: [String],
        readableRoots: [String] = [],
        protectedReadRoots: [String] = [],
        explicitProtectedReadAllowRoots: [String] = [],
        executablePath: String = "/bin/sh",
        script: String
    ) -> Int32 {
        let args = ExecutionSandbox.makeArguments(
            profile: profile,
            writableRoots: writableRoots,
            readableRoots: readableRoots,
            protectedReadRoots: protectedReadRoots,
            explicitProtectedReadAllowRoots: explicitProtectedReadAllowRoots,
            executablePath: executablePath,
            arguments: ["-c", script]
        )
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ExecutionSandbox.sandboxExecPath)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            Issue.record("Failed to launch sandbox-exec: \(error)")
            return -1
        }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Like `runConfined` but captures stdout, so a test can prove output actually
    /// flowed (not merely that the process exited 0).
    private func runConfinedCapturingStdout(
        profile: String,
        writableRoots: [String],
        readableRoots: [String] = [],
        protectedReadRoots: [String] = [],
        explicitProtectedReadAllowRoots: [String] = [],
        currentDirectory: URL? = nil,
        executablePath: String = "/bin/sh",
        arguments: [String]? = nil,
        script: String = ""
    ) -> (status: Int32, stdout: String) {
        let args = ExecutionSandbox.makeArguments(
            profile: profile,
            writableRoots: writableRoots,
            readableRoots: readableRoots,
            protectedReadRoots: protectedReadRoots,
            explicitProtectedReadAllowRoots: explicitProtectedReadAllowRoots,
            executablePath: executablePath,
            arguments: arguments ?? ["-c", script]
        )
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ExecutionSandbox.sandboxExecPath)
        process.arguments = args
        process.currentDirectoryURL = currentDirectory
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            Issue.record("Failed to launch sandbox-exec: \(error)")
            return (-1, "")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    /// Launches an already-wrapped plan (whose `executablePath` is `sandbox-exec`)
    /// exactly as the runner would, returning the termination status.
    private func runWrappedPlan(_ plan: AgentRuntimeProcessLaunchPlan) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: plan.executablePath)
        process.arguments = plan.arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            Issue.record("Failed to launch wrapped plan: \(error)")
            return -1
        }
        process.waitUntilExit()
        return process.terminationStatus
    }
}

/// A `FileManager` whose `isExecutableFile` is forced, so the sandbox decision's
/// `sandbox_exec_missing` branch is testable on a machine that has sandbox-exec.
private final class StubExecutableFileManager: FileManager {
    let executableExists: Bool
    init(executableExists: Bool) {
        self.executableExists = executableExists
        super.init()
    }
    override func isExecutableFile(atPath path: String) -> Bool { executableExists }
}

/// Opens a listening TCP socket on an ephemeral 127.0.0.1 port and returns it.
/// The caller owns the fd and must `close` it. `connect` to this port succeeds
/// at the kernel level without an explicit `accept`, which is all the network
/// boundary test needs.
private func makeLoopbackListener() -> (fd: Int32, port: UInt16)? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }

    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")

    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0, listen(fd, 4) == 0 else { close(fd); return nil }

    var boundAddr = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let named = withUnsafeMutablePointer(to: &boundAddr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &len)
        }
    }
    guard named == 0 else { close(fd); return nil }

    return (fd, UInt16(bigEndian: boundAddr.sin_port))
}
