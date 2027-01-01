import ASTRACore
import Foundation

/// The words of the page of a new capability, and of the change of one.
enum CapabilityNewWords {
    static let newTitle = "New capability"
    static let newDetail = "Set it up once, and turn it on in any workspace"
    static let editDetail = "It changes in every workspace that uses it"
    static func editTitle(_ name: String) -> String { "Edit \(name)" }

    static let nameDetail = "What you and your tasks call it"
    static let nameHint = "For example: Delivery checks"
    static let lineDetail = "One line, for the list"
    static let lineHint = "For example: Check the files before a delivery"

    static let textTitle = "What tasks should know"
    static func textDetail(_ need: CapabilityFormNeed) -> String {
        need == .server
            ? "Optional. A server says by itself what it can do."
            : "Write it as you would explain it to a new colleague"
    }
    static func textHint(_ need: CapabilityFormNeed) -> String {
        need == .server
            ? "For example: Look only for papers of the last five years."
            : "For example: Before a delivery, count the files of each partner…"
    }

    static let writeDraft = "Write a first draft"
    static let writeDraftHelp = "ASTRA writes it from the name and the line above. You correct it."
    static let writing = "Writing"

    static let startsOff = "It starts off in every workspace."
    static let saved = "Saved. Tasks use it from their next message."
    /// `keys`: those that the person still has to enter.
    static func added(connects: Bool, keys: [String] = []) -> String {
        if connects { return "Added. Now connect an account." }
        guard !keys.isEmpty else { return "Added. Now turn it on where tasks need it." }
        return "Added. Turn it on where tasks need it, and then enter \(names(keys)) in “All settings…”."
    }

    static func saveTitle(_ form: CapabilityForm) -> String {
        if form.editing != nil { return "Save" }
        return form.connectsAnAccount ? "Add, and connect an account" : "Add capability"
    }

    /// For someone who went to another page while it was saved.
    static func notSaved(_ form: CapabilityForm, because reason: String) -> String {
        let name = form.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(name) was not \(form.editing == nil ? "added" : "saved"). \(reason)"
    }

    // MARK: What it needs

    static func title(_ need: CapabilityFormNeed) -> String {
        switch need {
        case .nothing: "Nothing else"
        case .program: "A program on this Mac"
        case .account: "An account in another service"
        case .server: "An MCP server"
        }
    }

    static func detail(_ need: CapabilityFormNeed) -> String {
        switch need {
        case .nothing: "Tasks only read what you wrote"
        case .program: "For example dbt, psql or a script of yours"
        case .account: "A site with an address and a key, such as a tracker"
        case .server: "Someone gave you an address, or a command that starts it"
        }
    }

    static let programHint = "For example: dbt"
    static let programMissing = "This Mac does not have it. Tasks can use it after you install it."
    static func programFound(_ path: String) -> String { "Found on this Mac: \(path)" }

    static let signInTitle = "How people sign in"
    static let signInDetail = "You type the address and the key in the next step."
    static let signInDetailWithoutKey = "You type the address in the next step."
    static func title(_ kind: CapabilitySignInKind) -> String {
        switch kind {
        case .token: "A token"
        case .password: "A user and a password"
        case .none: "No key"
        }
    }

    // MARK: The server

    static let serverField = "Address or command"
    static let serverHint = "https://papers.example.org/mcp  or  npx paper-server"
    static let checkRunsCommand = "Check runs this command on this Mac."
    static let checking = "Starting the server to see what it can do."
    static let checkingAddress = "Asking the server what it can do."
    /// ASTRA has no sign-in of its own for a server at an address. A program gets
    /// its key from the settings of a workspace.
    static func asksForSignIn(isProgram: Bool) -> String {
        isProgram
            ? "It needs a key. You enter it in “All settings…” after you turn it on in a workspace."
            : "It works, and it asks for a sign-in. Tasks can use it once your agent is signed in there."
    }

    /// ASTRA reads the names in the JSON of a server, and not what stands behind
    /// them. A server can work without them in the check, and not in a task.
    static func notKept(_ keys: [String]) -> String {
        "ASTRA does not keep what this text gives for \(names(keys)). "
            + "Enter it in “All settings…” after you turn the server on in a workspace."
    }

    /// The names of what the programs on this Mac get.
    static func keys(of servers: [PluginMCPServer]) -> [String] {
        servers.filter { $0.transport == .stdio }.flatMap(\.environmentKeys)
    }

    private static func names(_ keys: [String]) -> String {
        let shown = keys.count > 4 ? keys.prefix(3) + ["\(keys.count - 3) more"] : keys
        return shown.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
    }

    /// Under it, because a program can also stop for another reason.
    static func lastWords(_ line: String) -> String { "The server said: “\(line)”" }
    static let didNotAnswer = "The server did not answer."

    /// Nobody reads forty names in one sentence.
    static let maximumTools = 6

    static func works(tools: [String]) -> String {
        guard !tools.isEmpty else { return "It works, and it has no tools." }
        let count = tools.count == 1 ? "1 tool" : "\(tools.count) tools"
        // "And 1 more" would take the place of the one name it stands for.
        guard tools.count > maximumTools + 1 else {
            return "It works, and it has \(count): \(tools.joined(separator: ", "))."
        }
        let shown = tools.prefix(maximumTools).joined(separator: ", ")
        return "It works, and it has \(count): \(shown) and \(tools.count - maximumTools) more."
    }

    /// Whether Check starts something on this Mac. The first letters of an
    /// address are not a command.
    static func runsCommand(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !["https://", "http://"].contains(where: { $0.hasPrefix(text.lowercased()) }),
              let intent = MCPInstallIntentParser.parse(text) else { return false }
        return intent.transport == .stdio || intent.serverSpecs.contains { $0.transport == .stdio }
    }
}
