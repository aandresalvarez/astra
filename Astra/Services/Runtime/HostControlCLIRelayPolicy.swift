import Foundation
import ASTRACore
import HostControlToolSupport

enum HostControlCLIRelayPolicy {
    static let manifestMarker = "__astra_typed_host_control_relay__"

    static func isEnabled(in render: ProviderPolicyRender) -> Bool {
        render.allowedShellPatterns.contains(manifestMarker)
    }

    static func mentionsRelay(_ command: String) -> Bool {
        command.range(
            of: #"(^|[^A-Za-z0-9_-])astra-host-control([^A-Za-z0-9_-]|$)"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    static func allows(_ command: String) -> Bool {
        guard let tokens = shellTokens(command),
              tokens.first == "astra-host-control",
              tokens.count >= 2 else {
            return false
        }

        switch tokens[1].lowercased() {
        case "mail":
            return MailReadRequest.arguments(fromCLI: Array(tokens.dropFirst(2))) != nil
        case "history":
            guard let values = pairedOptions(Array(tokens.dropFirst(2)), allowed: ["--event-id", "--before-id", "--offset"]) else { return false }
            var args: [String: Any] = [:]
            if let id = values["--event-id"] { args["event_id"] = id }
            if let id = values["--before-id"] { args["before_id"] = id }
            if let raw = values["--offset"] {
                guard let offset = Int(raw) else { return false }
                args["offset"] = offset
            }
            return TaskHistoryReadRequest.parse(args) != nil
        case "jira":
            return allowsJira(Array(tokens.dropFirst(2)))
        case "redcap":
            return allowsREDCap(Array(tokens.dropFirst(2)))
        case "ssh":
            return allowsSSH(Array(tokens.dropFirst(2)))
        case "github" where tokens.count > 2 && tokens[2] == GitHubReviewHostControlOperations.postReviewOption:
            // Exactly one bare review file name, as the binary's own parser and
            // the broker accept: nothing else rides along with a request to post.
            return tokens.count == 4 && GitHubReviewHostControlOperations.isReviewFileName(tokens[3])
        case "github" where tokens.count > 2 && tokens[2] == GitHubChangeHostControlOperations.operationOption:
            // One change, spelled exactly as the binary's parser and the broker
            // accept it: the same rule decides all three.
            return GitHubChangeHostControlOperations.arguments(fromCLI: Array(tokens.dropFirst(2))) != nil
        case "github", "gcloud", "bq":
            let arguments = tokens.dropFirst(2).drop(while: { $0 == "--" })
            return !arguments.isEmpty
        default:
            return false
        }
    }

    /// A relay call whose outcome ASTRA's own typed workflow records: a Jira
    /// proposal, sent and receipted in Auto and offered for review below it,
    /// a request to post a GitHub review file, or a request to make a GitHub
    /// change. Only a call `allows` accepts, so it is that one command with
    /// nothing beside or inside it.
    static func isTypedExternalAction(_ command: String) -> Bool {
        guard allows(command), let tokens = shellTokens(command), tokens.count > 2 else { return false }
        switch tokens[1].lowercased() {
        case "jira":
            return pairedOptions(Array(tokens.dropFirst(2)), allowed: jiraOptions)
                .map { JiraHostControlOperations.proposalOperations.contains(jiraOperation($0)) } == true
        case "github":
            return tokens[2] == GitHubReviewHostControlOperations.postReviewOption
                || tokens[2] == GitHubChangeHostControlOperations.operationOption
        default:
            return false
        }
    }

    private static let jiraOptions: Set<String> = [
        "--operation", "--alias", "--issue-key", "--jql",
        "--max-results", "--start-at", "--next-page-token", "--timeout-seconds",
        "--arguments-file"
    ]

    private static func jiraOperation(_ options: [String: String]) -> String {
        (options["--operation"] ?? "status")
            .replacingOccurrences(of: "-", with: "_")
            .lowercased()
    }

    private static func allowsJira(_ arguments: [String]) -> Bool {
        guard let options = pairedOptions(arguments, allowed: jiraOptions) else {
            return false
        }

        let operation = jiraOperation(options)

        // Both lists come from the broker, as REDCap's does below. This policy,
        // the broker, and the `astra-host-control` parser have to agree on which
        // operations exist, and a hand-written copy here is how a proposal the
        // broker offers becomes one the agent is denied at the shell.
        if JiraHostControlOperations.proposalOperations.contains(operation) {
            // A proposal is a ticket body or comment the user is going to read
            // and approve. As a shell argument it would arrive through
            // `shellTokens`, which rejects newlines, `$` and backticks, so any
            // real text fails and the survivors are the ones mangled into a
            // single line. So the fields travel in a JSON file the agent
            // wrote, and the command carries only that file's *name*.
            //
            // Nothing else is accepted next to it: the file is the payload, and
            // a second source for the same field would leave the user
            // reviewing whichever one won. The name is a bare file name, so
            // there is no path here for a traversal to hide in; the broker
            // resolves it under the task folder and refuses anything else.
            guard let file = options["--arguments-file"],
                  JiraHostControlOperations.isValidArgumentsFileName(file),
                  Set(options.keys).isSubset(of: ["--operation", "--alias", "--arguments-file", "--timeout-seconds"]) else {
                return false
            }
            return validPositiveDouble(options["--timeout-seconds"])
        }

        guard JiraHostControlOperations.readOperations.contains(operation),
              options["--arguments-file"] == nil else {
            return false
        }
        if let value = options["--max-results"],
           Int(value).map({ $0 > 0 }) != true {
            return false
        }
        if let value = options["--start-at"],
           Int(value).map({ $0 >= 0 }) != true {
            return false
        }
        return validPositiveDouble(options["--timeout-seconds"])
    }

    /// The operation list is read from the broker rather than restated here.
    /// This allowlist and the broker's own validation have to agree, and a
    /// second copy of the list is how they stop agreeing.
    private static func allowsREDCap(_ arguments: [String]) -> Bool {
        guard let options = pairedOptions(
            arguments,
            allowed: [
                "--operation", "--alias", "--fields", "--forms", "--records",
                "--report-id", "--raw-or-label", "--timeout-seconds"
            ]
        ) else {
            return false
        }

        let operation = (options["--operation"] ?? "status").lowercased()
        guard REDCapHostControlPolicy.readOperations.contains(operation) else {
            return false
        }
        if let reportID = options["--report-id"], !reportID.allSatisfy(\.isNumber) {
            return false
        }
        if operation == "report", options["--report-id"] == nil {
            return false
        }
        if let rawOrLabel = options["--raw-or-label"],
           !["raw", "label"].contains(rawOrLabel.lowercased()) {
            return false
        }
        for key in ["--fields", "--forms", "--records"] {
            guard let list = options[key] else { continue }
            guard validREDCapIdentifierList(list) else { return false }
        }
        return validPositiveDouble(options["--timeout-seconds"])
    }

    private static func validREDCapIdentifierList(_ value: String) -> Bool {
        let entries = value.split(separator: ",", omittingEmptySubsequences: false)
        guard !entries.isEmpty, entries.count <= REDCapRequestPolicy.maximumIdentifiers else {
            return false
        }
        return entries.allSatisfy {
            String($0).range(
                of: REDCapRequestPolicy.identifierPattern,
                options: .regularExpression
            ) != nil
        }
    }

    private static func allowsSSH(_ arguments: [String]) -> Bool {
        guard let options = pairedOptions(
            arguments,
            allowed: ["--alias", "--timeout-seconds"]
        ),
        options["--alias"] != nil else {
            return false
        }
        return validPositiveDouble(options["--timeout-seconds"])
    }

    private static func pairedOptions(
        _ arguments: [String],
        allowed: Set<String>
    ) -> [String: String]? {
        guard arguments.count.isMultiple(of: 2) else { return nil }
        var options: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let key = arguments[index]
            let value = arguments[index + 1]
            guard allowed.contains(key),
                  options[key] == nil,
                  !value.isEmpty else {
                return nil
            }
            options[key] = value
            index += 2
        }
        return options
    }

    private static func validPositiveDouble(_ value: String?) -> Bool {
        guard let value else { return true }
        guard let number = Double(value) else { return false }
        return number.isFinite && number > 0
    }

    private enum Quote {
        case single
        case double
    }

    static func shellTokens(_ command: String) -> [String]? {
        // A line break separates shell commands. Reject it before the
        // whitespace tokenizer could turn two commands into one valid call.
        guard !command.unicodeScalars.contains(where: { $0.value == 10 || $0.value == 13 }) else { return nil }
        var tokens: [String] = []
        var token = ""
        var quote: Quote?
        var escaping = false

        func finishToken() {
            guard !token.isEmpty else { return }
            tokens.append(token)
            token = ""
        }

        for character in command {
            if escaping {
                guard character != "\n", character != "\r" else { return nil }
                token.append(character)
                escaping = false
                continue
            }

            switch quote {
            case .single:
                if character == "'" {
                    quote = nil
                } else {
                    token.append(character)
                }
            case .double:
                if character == "\"" {
                    quote = nil
                } else if character == "\\" {
                    escaping = true
                } else {
                    guard character != "$", character != "`",
                          character != "\n", character != "\r" else {
                        return nil
                    }
                    token.append(character)
                }
            case nil:
                if character.isWhitespace {
                    finishToken()
                } else if character == "'" {
                    quote = .single
                } else if character == "\"" {
                    quote = .double
                } else if character == "\\" {
                    escaping = true
                } else {
                    guard !";&|<>\n\r`$(){}~*?[]#!".contains(character) else {
                        return nil
                    }
                    token.append(character)
                }
            }
        }

        guard quote == nil, !escaping else { return nil }
        finishToken()
        return tokens
    }
}
