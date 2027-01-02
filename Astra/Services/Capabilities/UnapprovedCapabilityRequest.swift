import Foundation
import ASTRACore
import ASTRAModels

/// Whether a turn asks for a capability that waits for approval. The launch
/// leaves such a capability out and goes on (`TaskCapabilityResolver`), so the
/// run stops only when the turn names it, or one of its skills, tools, accounts
/// or servers, and nothing the launch may use answers to that name.
///
/// One shared word is not asking: "okay new one to review" stopped every launch
/// in a workspace with "New Capability".
struct UnapprovedCapabilityRequest {
    private let workspace: Workspace
    /// As the person wrote it: line breaks tell where a sentence starts.
    private let text: String
    private let words: String
    /// The same with file names left in, for a name that looks like one ("Node.js").
    private let textWithFiles: String
    private let inventory: TaskCapabilityPromptScope
    private let usableTools: [LocalTool]
    private let usableConnectors: [Connector]
    /// What the launch may use, as `words(in:)` writes it.
    private let usableNames: Set<String>

    init(task: AgentTask, workspace: Workspace, packages: [PluginPackage], policyContext: CapabilityCatalogPolicyContext,
         snapshot: TaskCapabilityResolutionSnapshot, submittedText: String) {
        self.workspace = workspace
        inventory = snapshot.fullInventory
        let turn = Self.writtenTurn(snapshot, submittedText: submittedText, task: task)
        textWithFiles = Self.withoutPaths(Self.words(in: turn).isEmpty ? "\(task.title)\n\(task.goal)" : turn)
        text = Self.withoutFileNames(textWithFiles)
        words = Self.words(in: text)

        let enabled = Set(WorkspaceCapabilityActivation.state(of: workspace).capabilityIDs)
        let runnable = packages.filter {
            enabled.contains($0.id) && CapabilityCatalogPolicy.decision(for: $0, context: policyContext).canRun
        }
        let blocked = enabled.subtracting(runnable.map(\.id))
        let launch = snapshot.providerLaunch
        usableTools = launch.reachableLocalTools.filter { !CapabilityRuntimeResourceMatcher.isOrigin($0.originPackageID, in: blocked) }
        // Whoever created an account, a plugin that may run can bind it.
        let bound = Set(runnable.compactMap { WorkspaceCapabilityActivation.activation(for: $0.id, in: workspace) }
            .flatMap(\.bindings).filter { !$0.isDeleted }.compactMap { $0.account?.id })
        usableConnectors = launch.reachableConnectors.filter {
            bound.contains($0.id) || !CapabilityRuntimeResourceMatcher.isOrigin($0.originPackageID, in: blocked)
        }
        let names = runnable.flatMap { [$0.name] + $0.tags + $0.mcpServers.map(\.displayName) }
            + TaskCapabilityResolver(task: task).launchSkills.map(\.name)
            + usableTools.map(\.name) + usableConnectors.flatMap { [$0.name] + Self.service($0.serviceType) }
        usableNames = Set(names.map(Self.words(in:)))
    }

    func asks(for package: PluginPackage) -> Bool {
        let activation = WorkspaceCapabilityActivation.activation(for: package.id, in: workspace)
        // The person's rows that replaced its own stand for it too.
        let overriding = Set(activation?.overridingRowIDs ?? [])
        func isPackageRow(_ origin: String?, _ id: UUID) -> Bool {
            CapabilityRuntimeResourceMatcher.isOrigin(origin, in: [package.id]) || overriding.contains(id.uuidString)
        }

        // "Jira" is no ordinary word in a capability that connects to Jira.
        let services = package.connectors.flatMap { Self.service($0.serviceType) }
        // Tags classify ("review", "pull-requests"), so one of several words
        // counts only in a plain request, unless it is part of the package's
        // name: "google-drive" in "Google Drive Browser".
        let tags = package.tags.filter { Self.words(in: $0).contains(" ") }
        let nameTags = tags.filter { " \(Self.words(in: package.name)) ".contains(" \(Self.words(in: $0)) ") }
        // A row may have been renamed since.
        let skills = package.skills.map(\.name)
            + inventory.behaviorSkills.filter { isPackageRow($0.originPackageID, $0.id) }.map(\.name)
        let connectors = package.connectors.filter { spec in
            !usableConnectors.contains { CapabilityRuntimeResourceMatcher.connectorMatches(spec, connector: $0) }
        }.map(\.name)
        let usableAccountIDs = Set(usableConnectors.map(\.id))
        // Those it binds, and those it created that got here another way.
        let accounts = ((activation?.bindings ?? []).filter { !$0.isDeleted }.compactMap(\.account)
            + inventory.connectors.filter { isPackageRow($0.originPackageID, $0.id) })
            .filter { !$0.isDeleted && !usableAccountIDs.contains($0.id) }
            .flatMap { [$0.name, WorkspaceCapabilityActivation.alias(of: $0, in: workspace)] }
        if ([package.name] + nameTags + skills + connectors + accounts + package.mcpServers.map(\.displayName))
            .contains(where: { isNamed($0, services: Set(services.map(Self.words(in:)))) }) {
            return true
        }
        // So does a service no name here tells of: "fix the GitHub link" needs
        // no GitHub account.
        if (tags + services).contains(where: { !isUsable($0) && isPlainlyRequested($0) }) { return true }

        // A tool's name is often an instruction ("Run tests"), so it counts only
        // as a name, however many words it has.
        let tools = package.localTools.filter { spec in
            !usableTools.contains { CapabilityRuntimeResourceMatcher.toolMatches(spec, tool: $0) }
        }.map(\.name) + inventory.localTools.filter { isPackageRow($0.originPackageID, $0.id) }.map(\.name)
        return tools.contains { !isUsable($0) && (isWrittenAsAName($0) || isPlainlyRequested($0) || Self.isDistinctive($0) && hasWords(of: $0)) }
    }

    /// Empty for a connector to no service in particular.
    private static func service(_ type: String) -> [String] {
        let type = CapabilityRuntimeResourceMatcher.normalizedServiceType(type)
        return type.isEmpty || type == "custom" ? [] : [type]
    }

    private func isUsable(_ name: String) -> Bool {
        usableNames.contains(Self.words(in: name))
    }

    private func isNamed(_ name: String, services: Set<String>) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isUsable(name) else { return false }
        // One word with a capital of its own may be ordinary wording ("please
        // review this"), so it counts only as a name, or in a plain request.
        let isOrdinaryWord = !Self.words(in: name).contains(" ") && !Self.isDistinctive(name)
            && !services.contains(Self.words(in: name)) && name.first.map { $0.isUppercase || $0.isLowercase } == true
        return isOrdinaryWord ? isWrittenAsAName(name) || isPlainlyRequested(name) : hasWords(of: name)
    }

    /// "use jira", in any case. What follows must not go on with the phrase:
    /// "use review comments" is about the comments.
    private func isPlainlyRequested(_ name: String) -> Bool {
        let words = Self.words(in: name).split(separator: " ")
        guard !words.isEmpty else { return false }
        let request = #"(?<![\p{L}\p{N}])(use|using|usa|usar|usando|utiliza|utilizar|utilizando)\s+"#
            + words.joined(separator: #"[^\p{L}\p{N}\n]+"#)
            + #"(?=\s*($|[.,;:!?\n])|\s+(to|for|on|and|now|please|para|en|y|ahora)(?![\p{L}\p{N}]))"#
        return Self.folded(text(for: name)).range(of: request, options: .regularExpression) != nil
    }

    /// "REDCap", "google-drive" and "s3" are nobody's ordinary wording.
    private static func isDistinctive(_ name: String) -> Bool {
        !name.contains(where: \.isWhitespace)
            && (name.contains { $0.isNumber || $0 == "-" || $0 == "_" }
                || name.contains(where: \.isLowercase) && name.dropFirst().contains(where: \.isUppercase))
    }

    private func hasWords(of name: String) -> Bool {
        let words = name.contains(".") ? Self.words(in: text(for: name)) : words
        let name = Self.words(in: name)
        guard !name.isEmpty else { return false }
        return Self.isWrittenWithoutSpaces(name) ? words.contains(name) : " \(words) ".contains(" \(name) ")
    }

    /// With its own capital, and not where a sentence, a line or a list item
    /// starts: "use Checklist".
    private func isWrittenAsAName(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.first?.isUppercase == true else { return false }
        let text = text(for: name)
        var start = text.startIndex
        while let found = text.range(of: name, range: start..<text.endIndex) {
            start = found.upperBound
            var before = text[..<found.lowerBound]
            if let next = text[found.upperBound...].first, next.isLetter || next.isNumber { continue }
            if let previous = before.last, previous.isLetter || previous.isNumber { continue }
            // Quotes and emphasis belong to the word: **Review** the PR.
            while let mark = before.last, "*_`\"'“‘«".contains(mark) { before.removeLast() }
            guard let previous = before.last(where: { $0.isNewline || !$0.isWhitespace }),
                  previous.isLetter || previous.isNumber || ",/@&+".contains(previous) else { continue }
            return true
        }
        return false
    }

    // MARK: The turn's text

    /// The turn intent keeps a turn on one line, and cuts the middle out of a
    /// very long one. This gives each part (the turn, and the one "try again"
    /// repeats) back as it was written. Long messages can differ only in the
    /// middle, so a cut one is read from the message it was taken from, and
    /// stays cut when that is not recorded.
    private static func writtenTurn(_ snapshot: TaskCapabilityResolutionSnapshot, submittedText: String, task: AgentTask) -> String {
        let messages = TaskHistoryRead.events(for: task, ofTypes: [
            TaskEventTypes.Conversation.userMessage.rawValue, TaskPlanConversationEventTypes.userMessage
        ])
        let sources = messages.filter { snapshot.contextTextEventIDs.contains($0.id) }.map(\.payload)
        return snapshot.providerLaunchContextText.components(separatedBy: "\n").enumerated().map { index, part in
            if part.contains(" \u{2026} "), part.count > 2 * keptEnd {
                // The first part is the turn itself, which may be the goal.
                let texts = sources + (index == 0 ? [submittedText, task.goal] : [])
                return texts.first { isCut(part, from: onOneLine($0)) } ?? original(of: part, in: texts) ?? part
            }
            return original(of: part, in: sources + [submittedText, task.goal]) ?? original(of: part, in: messages.map(\.payload)) ?? part
        }.joined(separator: "\n")
    }

    private static func original(of part: String, in texts: [String]) -> String? {
        texts.first { onOneLine($0) == part }
    }

    private static func isCut(_ part: String, from line: String) -> Bool {
        line.count > part.count && line.hasPrefix(part.prefix(keptEnd)) && line.hasSuffix(part.suffix(keptEnd))
    }

    /// Well inside each half of a cut turn that is kept.
    private static let keptEnd = 3_000

    private static func onOneLine(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A web address or a path names a place, not a capability:
    /// "https://github.com/team/data-app/pull/3", "src/google-drive.md". Each
    /// goes whole, in any script. "/Checklist" alone is no path.
    private static func withoutPaths(_ text: String) -> String {
        let character = #"[^\s/、。，「」（）()<>"“”]"#
        return [
            #"[A-Za-z][A-Za-z0-9+.\-]*://[^\s、。，「」（）()<>"“”]*"#,
            "\(character)*(/\(character)*){2,}",
            "\(character)+/\(character)+"
        ].reduce(text) { $0.replacingOccurrences(of: $1, with: " ", options: .regularExpression) }
    }

    /// Nor does a file: "Checklist.md". An extension is all in one case, unlike
    /// a sentence that starts without a space ("Checklist.Then").
    private static func withoutFileNames(_ text: String, except kept: Set<String> = []) -> String {
        var result = "", rest = text.startIndex
        for file in fileNames(in: text) where !kept.contains(text[file].lowercased()) {
            result += text[rest..<file.lowerBound] + " "
            rest = file.upperBound
        }
        return result + text[rest...]
    }

    private static func fileNames(in text: String) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        while let next = text.range(of: #"[\p{L}\p{N}_.\-]+\.([a-z][a-z0-9]*|[A-Z][A-Z0-9]*)(?![\p{L}\p{N}])"#,
                                    options: .regularExpression, range: (found.last?.upperBound ?? text.startIndex)..<text.endIndex) {
            found.append(next)
        }
        return found
    }

    /// The turn without file names, but for what looks like one in `name`:
    /// "use Node.js" names it, "review Node.js.md" does not.
    private func text(for name: String) -> String {
        let kept = Self.fileNames(in: name).map { name[$0].lowercased() }
        return kept.isEmpty ? text : Self.withoutFileNames(textWithFiles, except: Set(kept))
    }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// Words in any script, apart by one space.
    private static func words(in text: String) -> String {
        folded(text)
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
    }

    /// Chinese, Japanese and Thai put no space around a name, and Korean adds
    /// its particles to it.
    private static func isWrittenWithoutSpaces(_ name: String) -> Bool {
        name.range(of: #"[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}\p{Thai}]"#, options: .regularExpression) != nil
    }
}
