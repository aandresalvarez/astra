import Foundation
import ASTRACore

/// What a new capability needs to work, besides what the person writes.
enum CapabilityFormNeed: String, CaseIterable, Sendable {
    case nothing, program, account, server
}

/// How people sign in to the service of an account.
enum CapabilitySignInKind: String, CaseIterable, Sendable {
    case token, password, none
}

/// The page of a new capability, or of one the person changes, as it is filled in.
struct CapabilityForm: Equatable, Sendable {
    var name = ""
    /// One line, for the list.
    var line = ""
    /// What tasks should know.
    var instructions = ""
    var need = CapabilityFormNeed.nothing
    /// The name of a command, or a path.
    var program = ""
    var signIn = CapabilitySignInKind.token
    /// An address or a command, as somebody gave it.
    var server = ""
    /// What the check found for exactly this text of `server`.
    var checkedServer: MCPServerFinding?
    /// The page starts with the MCP server, and does not ask what it needs.
    let startsWithServer: Bool
    /// The one the person changes. Nil for a new one.
    let editing: PluginPackage?

    init(startsWithServer: Bool = false) {
        self.startsWithServer = startsWithServer
        editing = nil
        if startsWithServer { need = .server }
    }

    init(editing package: PluginPackage) {
        startsWithServer = false
        editing = package
        name = package.name
        line = package.description
        instructions = CapabilityFormEdit.text(of: package)
    }

    var canSave: Bool {
        guard !name.isBlank else { return false }
        if let editing { return !instructions.isBlank || CapabilityFormEdit.worksWithoutText(editing) }
        switch need {
        case .nothing: return !instructions.isBlank
        case .program: return !program.isBlank
        case .account: return true
        case .server: return serverFinding != nil
        }
    }

    /// What was found, only when it is about the text that is there now.
    var serverFinding: MCPServerFinding? {
        guard let checkedServer, !server.isBlank, checkedServer.input.trimmed == server.trimmed else { return nil }
        return checkedServer
    }

    /// Takes the answer of a check of `input`. An answer about another text is
    /// dropped. Name and line come from the server only where nothing is written.
    /// A server that asks for a sign-in is taken too: ASTRA knows how to reach
    /// it, and not yet which tools it has.
    mutating func take(_ result: MCPServerCheckResult, for input: String) {
        guard input.trimmed == server.trimmed else { return }
        switch result {
        case .works(let finding):
            checkedServer = finding
            if name.isBlank { name = finding.name ?? finding.server.displayName }
            if line.isBlank, let found = finding.line { line = found }
        case .needsSignIn(let server, _):
            checkedServer = MCPServerFinding(
                input: input, server: server, name: nil, line: nil, tools: [], needsSignIn: true
            )
            if name.isBlank { name = server.displayName }
        case .failed:
            checkedServer = nil
        }
    }

    /// The package to add, or the changed one with its next version.
    func package(installed: [PluginPackage]) throws -> PluginPackage {
        guard canSave else { throw CapabilityFormError.incomplete }
        let others = installed.filter { $0.id != editing?.id }
        let wanted = name.trimmed
        guard !others.contains(where: { $0.name.trimmed.localizedCaseInsensitiveCompare(wanted) == .orderedSame }) else {
            throw CapabilityFormError.nameTaken(wanted)
        }
        if let editing { return try CapabilityFormEdit.changed(editing, by: self) }
        return try CapabilityFormPackage(form: self, installed: installed).package()
    }

    /// Whether this page can change it: one that the person made or added from a
    /// file, with a text this page can show whole. The package does not say that
    /// it came from a source; `CapabilityEntry.canEdit` knows that too.
    static func canEdit(_ package: PluginPackage) -> Bool {
        CapabilityFormEdit.canEdit(package)
    }
}

enum CapabilityFormError: LocalizedError, Equatable {
    case incomplete
    /// Another one has this name.
    case nameTaken(String)
    /// What is written for the program is no name of a program and no whole path.
    case programNotUsable(String)
    /// The program is there, at a path with a space.
    case programPathHasSpace
    /// Nothing is at this path. Perhaps the rest of the path stands behind it.
    case programNotThere(String)
    /// What stands behind the program has a key in it.
    case keyBehindProgram
    /// This page cannot change it.
    case notEditable(String)

    var errorDescription: String? {
        switch self {
        case .incomplete: "Something is missing."
        case .nameTaken(let name): "\(name) is already in the list. Choose another name."
        case .programNotUsable(let program):
            "ASTRA cannot start “\(program)”. Write only the name of the program, or its whole path."
        case .programPathHasSpace:
            "ASTRA cannot start a program whose path has a space. Move it, or make a link to it, and write that path."
        case .programNotThere(let path): "There is no program at \(path). ASTRA cannot start one whose path has a space."
        case .keyBehindProgram: "A key is written behind the program, and ASTRA would save it as plain text. Leave it out."
        case .notEditable(let name): "\(name) cannot be changed here."
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var isBlank: Bool { trimmed.isEmpty }
}
