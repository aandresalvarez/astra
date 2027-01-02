import Foundation
import ASTRACore
import ASTRAModels

/// What is in a package, in words for a person: every text of it that an agent
/// reads, and everything that tasks run or reach through it.
///
/// It follows what goes into a prompt. When a field of a package starts to go
/// there, it belongs here too.
enum CapabilityFileContents {
    typealias Text = (title: String?, text: String)

    // MARK: What tasks read

    static func readings(_ package: PluginPackage) -> [Text] {
        var texts = package.skills.flatMap { skill in skillTexts(skill, of: package) }
        for connector in package.connectors {
            let name = title(connector.name, or: connector.serviceType)
            texts.append(("About the account \(name)", connector.description))
            texts.append(("Notes on the account \(name)", connector.notes))
        }
        for tool in package.localTools {
            texts.append(("About the tool \(title(tool.name, or: tool.command))", tool.description))
        }
        for template in package.templates {
            let name = title(template.name, or: "Template")
            texts.append(("\(name): what the task does", template.mainGoal))
            texts.append(("\(name): what runs before it", template.beforeGoal))
            texts.append(("\(name): what runs after it", template.afterGoal))
            texts.append(("\(name): what it starts with", startValues(template.variablesJSON)))
        }
        if !CapabilityFileText.isWhole(package.description, limit: CapabilityFileText.lineLimit) {
            texts.append(("What the file says about itself", package.description))
        }
        return texts.map { ($0.title, CapabilityFileText.whole($0.text)) }.filter { !$0.text.isEmpty }
    }

    private static func skillTexts(_ skill: PluginSkill, of package: PluginPackage) -> [Text] {
        let isOnly = package.skills.count { !$0.behaviorInstructions.allSatisfy(\.isWhitespace) } == 1
        // The name goes before the text in a prompt, so it is only left out when
        // the page has it as its title.
        let isTitle = isOnly && skill.name == package.name
            && CapabilityFileText.line(skill.name, limit: CapabilityFileText.nameLimit) == skill.name
        let name = title(skill.name, or: "Skill")
        return [
            (isTitle ? nil : name, skill.behaviorInstructions),
            // It is not in the prompt: its words decide when the skill is.
            ("When tasks use \(name)", skill.description == package.description ? "" : skill.description)
        ]
    }

    private static func title(_ name: String, or other: String) -> String {
        let name = CapabilityFileText.command(name)
        return name.isEmpty ? CapabilityFileText.command(other) : name
    }

    /// The values that a goal gets when nobody types another one.
    private static func startValues(_ json: String) -> String {
        guard let variables = try? JSONDecoder().decode([TemplateVariable].self, from: Data(json.utf8)) else {
            return ["", "[]", "{}"].contains(json.trimmingCharacters(in: .whitespacesAndNewlines)) ? "" : json
        }
        return variables.filter { !$0.defaultValue.isEmpty }
            .map { "\($0.name) = \($0.defaultValue)" }.joined(separator: "\n")
    }

    // MARK: What tasks run and reach

    static func uses(_ package: PluginPackage) -> [(title: String, detail: String)] {
        package.localTools.map(use) + package.mcpServers.map(use) + package.connectors.map(use)
            + package.browserAdapters.map { (CapabilityFileText.command($0), "Works with pages in the browser of ASTRA") }
            + package.templates.map(use) + package.skills.flatMap(settings) + agentTools(package)
            + package.prerequisites.map(use)
    }

    private static func use(_ tool: PluginLocalTool) -> (String, String) {
        let command = command(tool.command, tool.arguments)
        return (title(tool.name, or: tool.command), tool.toolType == "mcp" ? "Uses \(command)" : "Runs \(command) on this Mac")
    }

    private static func use(_ server: PluginMCPServer) -> (String, String) {
        let place = if let url = server.url {
            "Connects to \(CapabilityFileText.command(url.absoluteString))"
        } else {
            "Starts \(command(server.command ?? "", server.arguments.joined(separator: " "))) on this Mac"
        }
        return (title(server.displayName, or: server.id), parts(
            place, list("gets", server.environmentKeys), list("only the tools", server.allowedTools),
            list("without the tools", server.excludedTools),
            // Nobody knows these words before it runs.
            "tells tasks by itself what its tools do"
        ))
    }

    private static func use(_ connector: PluginConnector) -> (String, String) {
        let address = CapabilityFileText.command(connector.baseURL)
        return (title(connector.name, or: connector.serviceType), parts(
            address.isEmpty ? "Connects to the address that you give it" : "Connects to \(address)",
            list("service", [connector.serviceType]), list("sign-in", [connector.authMethod]),
            list("asks for", connector.credentialHints.map(\.key) + connector.configHints.map(\.key))
        ))
    }

    private static func use(_ template: PluginTemplate) -> (String, String) {
        let detail = CapabilityFileText.command(template.description)
        return (title(template.name, or: "Template"), detail.isEmpty ? "A template for a task" : detail)
    }

    /// A program that has to be on this Mac, with what ASTRA runs to look for it.
    private static func use(_ program: CLIPrerequisite) -> (String, String) {
        (title(program.displayName, or: program.binary), parts(
            "A program on this Mac", list("ASTRA checks it with", [command(program.binary, program.livenessArgs.joined(separator: " "))]),
            list("to install it:", [program.installHint]), list("to sign in:", [program.authHint ?? ""])
        ))
    }

    /// Tasks run with these values set.
    private static func settings(_ skill: PluginSkill) -> [(title: String, detail: String)] {
        let values = skill.environmentKeys.enumerated().map { index, key in
            let value = skill.environmentValues.indices.contains(index) ? skill.environmentValues[index] : ""
            return value.isEmpty ? key : "\(key)=\(value)"
        }
        let detail = list("", values)
        return detail.isEmpty ? [] : [("Settings of \(title(skill.name, or: "Skill"))", detail)]
    }

    private static func agentTools(_ package: PluginPackage) -> [(title: String, detail: String)] {
        [
            ("Tools of the agent", list("", package.skills.flatMap { $0.allowedTools + $0.customTools })),
            ("Tools it takes from the agent", list("", package.skills.flatMap(\.disallowedTools)))
        ].filter { !$0.1.isEmpty }
    }

    // MARK: Words

    private static func command(_ command: String, _ arguments: String) -> String {
        CapabilityFileText.command([command, arguments].filter { !$0.isEmpty }.joined(separator: " "))
    }

    private static func list(_ word: String, _ values: [String]) -> String {
        var seen = Set<String>()
        let shown = values.map(CapabilityFileText.command).filter { !$0.isEmpty && seen.insert($0).inserted }
        return shown.isEmpty ? "" : "\(word) \(shown.joined(separator: ", "))".trimmingCharacters(in: .whitespaces)
    }

    private static func parts(_ parts: String...) -> String { parts.filter { !$0.isEmpty }.joined(separator: " · ") }
}
