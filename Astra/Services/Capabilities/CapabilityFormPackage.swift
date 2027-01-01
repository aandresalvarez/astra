import Foundation
import ASTRACore
import ASTRAModels

/// Makes the package of a new capability from the answers of its page.
struct CapabilityFormPackage {
    let form: CapabilityForm
    let installed: [PluginPackage]

    private var name: String { form.name.trimmed }
    private var line: String { form.line.trimmed }
    private var text: String { form.instructions.trimmed }

    /// What a task may do without asking, for a text that only informs. A task
    /// still gets what the workspace's own permission level gives it.
    static let readingTools = ["Read", "Glob", "Grep"]
    /// The same, and the shell: a program, and the address of an account, are
    /// used from there. The shipped capabilities with a program have this list.
    static let runningTools = readingTools + ["Bash"]

    func package() throws -> PluginPackage {
        switch form.need {
        case .nothing: return base(text: text, tools: Self.readingTools)
        case .program: return try withProgram()
        case .account: return withAccount()
        case .server: return try withServer()
        }
    }

    /// The factory of the editor, with IDs that stay when the name changes. It
    /// makes no skill for an empty text here: it would tell a task nothing.
    private func base(text: String, tools: [String]) -> PluginPackage {
        var package = CapabilityPackageFactory.makePackage(
            name: name, description: line, behaviorInstructions: text, allowedTools: text.isEmpty ? [] : tools
        )
        let slug = CapabilityFormID.slug(name)
        package.id = CapabilityFormID.free("local.\(slug)", installed: installed)
        for index in package.skills.indices { package.skills[index].id = slug }
        return package
    }

    // MARK: - A program

    private func withProgram() throws -> PluginPackage {
        try CapabilityFormProgram.refuseCutPath(form.program)
        guard let program = CapabilityFormProgram(form.program) else {
            throw CapabilityFormError.programNotUsable(form.program.trimmed)
        }
        guard !MCPServerKeys.isIn(arguments: program.arguments.split(separator: " ").map(String.init)) else {
            throw CapabilityFormError.keyBehindProgram
        }
        var package = base(text: program.named(in: text), tools: Self.runningTools)
        package.localTools = [program.tool(line: line)]
        package.prerequisites = program.prerequisite.map { [$0] } ?? []
        return package
    }

    // MARK: - An account

    /// The service has no type of its own in ASTRA: a name like "jira" would
    /// give it the operations and the checks of that service.
    static let accountService = "custom"

    private func withAccount() -> PluginPackage {
        var package = base(text: text, tools: Self.runningTools)
        var connector = PluginConnector(
            name: name, serviceType: Self.accountService, icon: "link", description: line, baseURL: "",
            authMethod: Self.method(of: form.signIn), credentialHints: Self.credentials(of: form.signIn),
            configHints: [
                .init(
                    key: "BASE_URL", hint: "The address of the service", isList: false,
                    storage: PluginConnector.ConfigHint.accountBaseURL
                )
            ],
            notes: ""
        )
        connector.id = CapabilityFormID.slug(name)
        package.connectors = [connector]
        return package
    }

    private static func method(of signIn: CapabilitySignInKind) -> String {
        switch signIn {
        case .token: "bearer"
        case .password: "basic"
        case .none: "none"
        }
    }

    /// The connection pages read what a field is from its key: `USERNAME` is
    /// shown as it is typed, the others are not.
    private static func credentials(of signIn: CapabilitySignInKind) -> [PluginConnector.CredentialHint] {
        switch signIn {
        case .token: [.init(key: "API_TOKEN", hint: "An API token or key of the service")]
        case .password:
            [.init(key: "USERNAME", hint: "Your user name in the service"), .init(key: "PASSWORD", hint: "Your password there")]
        case .none: []
        }
    }

    // MARK: - An MCP server

    /// The package that the review of a pasted server makes, with the name, the
    /// line and the text of this page.
    private func withServer() throws -> PluginPackage {
        guard let finding = form.serverFinding, let intent = MCPInstallIntentParser.parse(finding.input) else {
            throw CapabilityFormError.incomplete
        }
        var package = try MCPInstallPackageBuilder.package(from: intent)
        var server = finding.server
        server.id = CapabilityFormID.freeServer(server.id, installed: installed)
        package.id = CapabilityFormID.free("local.mcp.\(server.id.lowercased())", installed: installed)
        package.name = name
        package.description = line
        // The builder calls every author "Local". The person made this one too.
        let own = base(text: text, tools: Self.readingTools)
        package.author = own.author
        package.mcpServers = [server]
        if finding.needsSignIn { package.setupGuide += "\n" + MCPServerCheckWords.signInGuide }
        // The builder's skill only declares the keys that the server may get. A
        // text of the person takes its place and keeps the keys: one skill, one
        // text, which the page can show again.
        let keys = package.skills.first?.environmentKeys ?? []
        if var skill = own.skills.first {
            skill.environmentKeys = keys
            skill.environmentValues = Array(repeating: "", count: keys.count)
            package.skills = [skill]
        }
        return package
    }
}

/// The program that somebody wrote on the page: its name or its whole path, and
/// what stands behind it, which a task uses as its usual arguments.
struct CapabilityFormProgram: Equatable {
    let command: String
    let arguments: String

    /// Nil for what ASTRA would not start: a path that is not whole, or the
    /// signs with which a shell does more than run one program.
    init?(_ written: String) {
        let words = written.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = words.first else { return nil }
        let command = (first as NSString).expandingTildeInPath
        let arguments = words.dropFirst().joined(separator: " ")
        guard command.hasPrefix("/") || !command.contains("/"), !first.hasSuffix("/"),
              LocalToolSecurityPolicy.isSafe(command: command, arguments: arguments) else { return nil }
        self.command = command
        self.arguments = arguments
    }

    /// A path with a space would be cut in two, and its first half saved as the
    /// program. No other part of ASTRA starts such a path either.
    static func refuseCutPath(_ written: String, fileManager: FileManager = .default) throws {
        let words = written.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count > 1, let first = words.first else { return }
        let command = (first as NSString).expandingTildeInPath
        func isFile(_ path: String) -> Bool {
            var isFolder: ObjCBool = false
            return fileManager.fileExists(atPath: path, isDirectory: &isFolder) && !isFolder.boolValue
        }
        guard command.hasPrefix("/"), !isFile(command) else { return }
        let whole = (written.trimmed as NSString).expandingTildeInPath
        // The arguments can also stand behind such a path.
        let starts = (1..<words.count).map { last in ([command] + words[1...last]).joined(separator: " ") }
        throw ([whole] + starts).contains(where: isFile) ? CapabilityFormError.programPathHasSpace : .programNotThere(command)
    }

    var name: String { (command as NSString).lastPathComponent }
    private var known: CapabilityToolDetector.Candidate? {
        CapabilityToolDetector.knownCandidates.first { $0.command == command }
    }

    /// The text for tasks, which says that there is a program to use.
    func named(in text: String) -> String {
        guard !Self.names(name, in: text) else { return text }
        let sentence = "Use the program `\(command)` for this."
        return text.isEmpty ? sentence : text + "\n\n" + sentence
    }

    func tool(line: String) -> PluginLocalTool {
        PluginLocalTool(
            name: known?.name ?? name, description: known?.description ?? (line.isEmpty ? "Runs \(name)" : line),
            icon: "terminal", toolType: "cli", command: command, arguments: arguments
        )
    }

    /// Tells when the program is missing. For one that ASTRA does not know it
    /// only looks for the file: "--version" could mean anything to it.
    var prerequisite: CLIPrerequisite? {
        if let known { return known.prerequisite }
        let reportsVersion = HealthCheckPolicy.isReadOnly(binary: command, arguments: ["--version"])
        guard reportsVersion || HealthCheckPolicy.isExistenceOnly(binary: command, arguments: []) else { return nil }
        return CLIPrerequisite(
            binary: command, livenessArgs: reportsVersion ? ["--version"] : [], displayName: name,
            purpose: "Tasks run it.", installHint: "Install \(name), then look again."
        )
    }

    /// As a word of its own: "go" is not named by "good".
    private static func names(_ program: String, in text: String) -> Bool {
        var rest = text[...]
        while let found = rest.range(of: program, options: .caseInsensitive) {
            let before = found.lowerBound == text.startIndex ? nil : text[text.index(before: found.lowerBound)]
            let after = found.upperBound == text.endIndex ? nil : text[found.upperBound]
            if !isPartOfWord(before), !isPartOfWord(after) { return true }
            rest = text[found.upperBound...]
        }
        return false
    }

    private static func isPartOfWord(_ character: Character?) -> Bool {
        guard let character else { return false }
        return character.isLetter || character.isNumber || character == "_"
    }
}

/// Changing a capability on the same page: its name, its line and its text.
enum CapabilityFormEdit {
    static func canEdit(_ package: PluginPackage) -> Bool {
        guard !CapabilityLibrary.trustedBuiltInPackageIDs.contains(package.id),
              package.sourceMetadata?.kind != CapabilitySourceMetadata.builtIn().kind,
              !package.id.hasPrefix("skill."),
              CapabilityFormID.isUsable(package.id)
        else { return false }
        return package.skills.filter { !$0.behaviorInstructions.isBlank }.count <= 1 && nextVersion(of: package) != nil
    }

    /// Empty when a server brought only its keys: nobody wrote that text.
    static func text(of package: PluginPackage) -> String {
        guard let skill = package.skills.first(where: { !$0.behaviorInstructions.isBlank }),
              !onlyDeclaresKeys(skill) else { return "" }
        return skill.behaviorInstructions
    }

    static func onlyDeclaresKeys(_ skill: PluginSkill) -> Bool {
        skill.behaviorInstructions == MCPInstallPackageBuilder.environmentInstructions
    }

    static func worksWithoutText(_ package: PluginPackage) -> Bool {
        !package.connectors.isEmpty || !package.localTools.isEmpty || !package.mcpServers.isEmpty
            || !package.templates.isEmpty || !package.browserAdapters.isEmpty
    }

    /// 1.0.0 → 1.0.1. Nil when the version is no version, or cannot go up.
    static func nextVersion(of package: PluginPackage) -> String? {
        guard let version = SemanticVersion(string: package.version) else { return nil }
        let (patch, overflow) = version.patch.addingReportingOverflow(1)
        return overflow ? nil : SemanticVersion(version.major, version.minor, patch).description
    }

    static func changed(_ package: PluginPackage, by form: CapabilityForm) throws -> PluginPackage {
        guard canEdit(package), let version = nextVersion(of: package) else {
            throw CapabilityFormError.notEditable(package.name)
        }
        var changed = package
        changed.version = version
        changed.name = form.name.trimmed
        changed.description = form.line.trimmed
        let text = form.instructions.trimmed
        if let index = package.skills.firstIndex(where: { !$0.behaviorInstructions.isBlank }) {
            changed.skills[index] = skill(package.skills[index], of: package, changedTo: changed, text: text)
        } else if !text.isEmpty {
            changed.skills.append(newSkill(for: changed, text: text))
        }
        return changed
    }

    /// The skill has the name and the line of the capability when both were made
    /// together, and then it follows them. Its ID stays: the settings and the
    /// keys of every workspace hang on it.
    private static func skill(
        _ skill: PluginSkill, of package: PluginPackage, changedTo changed: PluginPackage, text: String
    ) -> PluginSkill {
        var skill = skill
        // The same text goes back as it was, with its spaces and lines. So does
        // one that nobody wrote, while nobody writes another.
        if skill.behaviorInstructions.trimmed != text, !(text.isEmpty && onlyDeclaresKeys(skill)) {
            skill.behaviorInstructions = text
        }
        if skill.description == package.description { skill.description = changed.description }
        if skill.name == package.name, changed.name != package.name {
            skill.id = skill.id ?? PluginComponent.defaultID(forName: skill.name)
            skill.name = changed.name
        }
        return skill
    }

    private static func newSkill(for package: PluginPackage, text: String) -> PluginSkill {
        let runs = !package.localTools.isEmpty || !package.connectors.isEmpty
        var skill = PluginSkill(
            name: package.name, icon: package.icon, description: package.description,
            allowedTools: runs ? CapabilityFormPackage.runningTools : CapabilityFormPackage.readingTools,
            disallowedTools: [], customTools: [], behaviorInstructions: text, environmentKeys: [], environmentValues: []
        )
        let taken = Set(package.skills.map(CapabilityResourceOrigin.componentID(for:)))
        let slug = CapabilityFormID.slug(package.name)
        skill.id = slug
        var number = 2
        while taken.contains(CapabilityResourceOrigin.componentID(for: skill)) {
            skill.id = "\(slug)-\(number)"
            number += 1
        }
        return skill
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var isBlank: Bool { trimmed.isEmpty }
}
