import Foundation
import ASTRACore

/// The question before a change of a page, in words: what is clicked or
/// written, and where.
struct TaskPageQuestion: Hashable, Sendable {
    let title: String
    let body: String
    /// Lower-case first word: the card puts its own words before it.
    let check: String
    /// The answer does not do it: the person does, on the page.
    let isForPerson: Bool

    /// - Parameter control: the name of the control, for a command that has only
    ///   its number.
    init?(_ request: PermissionRequest?, control: PageControlName?) {
        guard let all = Self.command(of: request)?.dropFirst() else { return nil }
        let words = ((try? BrowserToolCommandParser.sanitizedArguments(Array(all))) ?? Array(all))[...]
        var rest = BrowserToolArgumentCursor(Array(words.dropFirst()))
        func quoted(_ text: String?) -> String? {
            // The page chose some of these words. Nothing in them may look like
            // the end of the quote, or turn the text around.
            let words = (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let line = String(String.UnicodeScalarView(words.unicodeScalars.filter { ![.control, .format].contains($0.properties.generalCategory) }))
                .replacingOccurrences(of: "[“”]", with: "\"", options: .regularExpression)
            guard !line.isEmpty else { return nil }
            return "“" + (line.count > 48 ? line.prefix(47) + "…" : line) + "”"
        }
        func first(_ flags: String...) -> String? { flags.lazy.compactMap { rest.value(after: $0) }.first }
        // The numbers are read first, so that they are not taken for a text.
        let isNumbered = first("--analysis", "--analysis-id") != nil && first("--control", "--control-id") != nil
        // In the order of the page: the first of them says what is clicked. A
        // label beside a number or a selector is only what the agent says.
        let point = first("--x").flatMap(Double.init).flatMap { x in first("--y").flatMap(Double.init).map { "\(x), \($0)" } }
        let selector = first("--selector"), label = first("--label", "--name"), other = first("--placeholder", "--testid", "--test-id")
        let numbered = quoted(control?.name).map { $0 + (control?.position.map { " (\($0))" } ?? "") } ?? "a control without a name"
        let place = isNumbered ? numbered
            : quoted(selector) ?? point.map { "at \($0)" } ?? quoted(label ?? other)
        let action = (words.first ?? "").lowercased().filter(\.isLetter)
        // Then "Allow" would promise a click that the page refuses.
        if isNumbered, control?.isForPerson == true, ["click", "doubleclick", "clickcontrol"].contains(action) {
            title = "\(numbered.prefix(1).uppercased() + numbered.dropFirst()) is for you to press on the page"
            body = "ASTRA does not press this one for a task. If you want it, press it on the page yourself. Then let the agent continue: it looks at the page again."
            check = "continue when you pressed it, or without it."
            isForPerson = true
            return
        }
        // Only a rule of the person asks before these.
        if let name = words.first, !ShelfBrowserBridgeCommandRouter.commandChangesPage(name) {
            let opens = ShelfBrowserBridgeCommandRouter.commandOpensPage(name)
            let target = isNumbered ? numbered : quoted(first("--url", "--name", "--title") ?? rest.remainingText())
            title = !opens ? "Read the page?" : target.map { "Open \($0) on the page?" } ?? "Open something on the page?"
            body = "One of your rules asks before the agent uses the page. ASTRA lets this through in this run, and asks again before anything else."
            check = opens ? "allow only if the page may go there." : "allow only if the agent may see what is on the page."
            isForPerson = false
            return
        }
        let phrase: String? = switch action {
        case "click", "doubleclick":
            (place ?? quoted(first("--text") ?? first("--role"))).map { "Click \($0)" } ?? "Click"
        case "clickcontrol":
            (place ?? quoted(first("--query") ?? rest.remainingText())).map { "Click \($0)" } ?? "Click"
        case "act": Self.steps([
            first("--set", "--text").flatMap(quoted).map { "write \($0)" },
            first("--click").flatMap(quoted).map { "click \($0)" }
                ?? (isNumbered ? "click \(place ?? "a control")" : first("--click-control", "--click-control-id").map { _ in "click a control" })
        ])
        case "batch": "Make several changes"
        case "type", "fill", "setvalue", "text", "inserttext", "googledocsinsert":
            quoted(first("--text", "--body") ?? rest.remainingText()).map { "Write \($0)" + (place.map { " in \($0)" } ?? "") }
        case "replacetext", "googlefindreplace":
            quoted(first("--find", "--old")).map { old in
                "Replace \(old)" + (quoted(first("--with", "--replacement", "--text")).map { " with \($0)" } ?? "")
            }
        case "googledocsreplacedocument": "Replace all the text"
        case "keypress": Self.press(rest.values(after: "--mod") + rest.values(after: "--modifier"), first("--key") ?? rest.nextValue())
        default: nil
        }
        title = phrase.map { "\($0) on the page?" } ?? "Change the page?"
        body = "The agent wants to do this on the page. ASTRA lets this change through in this run, and asks again before any other."
            + (isNumbered && control?.position != nil ? " The number counts from the top of the page." : "")
        check = "allow only if this is what you want on the page."
        isForPerson = false
    }

    /// The words of what a request does on the page, with the browser tool or in
    /// a shell that does nothing else. Any other shell text is shown as it is,
    /// and so is one that opens a page: the person does not see that page yet.
    static func command(of request: PermissionRequest?) -> [String]? {
        guard case .shell(let command, let tool?) = request else { return nil }
        if AgentRuntimePolicyGuard.isBrowserBridgeTool(tool) { return BrowserShellText.toolWords(in: command) }
        guard ProviderToolSemantics.isShellTool(tool),
              let commands = BrowserShellText.pageCommands(in: command)?.filter({ $0.count > 1 }),
              !commands.contains(where: { ShelfBrowserBridgeCommandRouter.commandOpensPage($0[1]) }) else { return nil }
        let changes = commands.filter { ShelfBrowserBridgeCommandRouter.commandChangesPage($0[1]) }
        return changes.count > 1 ? [BrowserBridgeMCPProjection.toolCommand, "batch"] : changes.first
    }

    private static func press(_ modifiers: [String], _ key: String?) -> String? {
        key.map { "Press " + (modifiers + [$0]).joined(separator: "-") }
    }

    private static func steps(_ steps: [String?]) -> String? {
        let line = steps.compactMap(\.self).joined(separator: " and ")
        return line.isEmpty ? nil : line.prefix(1).uppercased() + line.dropFirst()
    }
}

/// What the numbers of the last analyses stand for. An agent says "click
/// control ctl_…", and the person must read which button that is.
final class BrowserControlNames: @unchecked Sendable {
    static let shared = BrowserControlNames()

    private let lock = NSLock()
    private var known: [(analysis: String, controls: [String: PageControlName], confirmable: Set<String>)] = []

    func remember(_ analysis: BrowserAnalysis) {
        var names: [String: String] = [:]
        for control in analysis.controls {
            names[control.controlID] = [control.redactedLabel, control.redactedName, control.redactedDisplayText(control.placeholder)]
                .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        // Money, access to an account and secrets stay with the person: they
        // press those in the page.
        let confirmable = Set(analysis.controls.filter {
            [.formSubmit, .destructive, .sendMessage].contains($0.risk) && names[$0.controlID] != nil
        }.map(\.controlID))
        func distance(_ control: BrowserControl, _ side: String) -> Double { (control.bounds[side] as? NSNumber)?.doubleValue ?? 0 }
        var controls: [String: PageControlName] = [:]
        for (name, same) in Dictionary(grouping: analysis.controls, by: { names[$0.controlID] }) {
            // Two buttons with one name are told apart by their order.
            let sorted = same.sorted { (distance($0, "centerY"), distance($0, "centerX")) < (distance($1, "centerY"), distance($1, "centerX")) }
            for (index, control) in sorted.enumerated() {
                controls[control.controlID] = PageControlName(
                    name: name, position: name != nil && same.count > 1 ? "\(index + 1) of \(same.count)" : nil,
                    isForPerson: control.risk.requiresUserConfirmation && !confirmable.contains(control.controlID)
                )
            }
        }
        lock.withLock { known = known.suffix(31) + [(analysis.analysisID, controls, confirmable)] }
    }

    /// Whether the word of the person is enough for this control.
    func canConfirm(_ control: String, of analysis: String) -> Bool {
        lock.withLock { known.last { $0.analysis == analysis }?.confirmable.contains(control) ?? false }
    }

    /// The name of the control in a command of the browser tool.
    func name(for request: PermissionRequest) -> PageControlName? {
        guard let command = TaskPageQuestion.command(of: request),
              let (analysis, control) = Self.numbers(in: command) else { return nil }
        return lock.withLock { known.last { $0.analysis == analysis }?.controls[control] }
    }

    static func numbers(in command: [String]) -> (analysis: String, control: String)? {
        var words = BrowserToolArgumentCursor(command)
        guard let analysis = words.value(after: "--analysis") ?? words.value(after: "--analysis-id"),
              let control = words.value(after: "--control") ?? words.value(after: "--control-id") else { return nil }
        return (analysis, control)
    }
}
