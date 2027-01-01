import Foundation

/// What the Capabilities page says. A switch changes the next run, and a run in
/// progress keeps what it has; the words here never promise more than that.
enum WorkspaceCapabilityWords {
    static let title = WorkspaceSectionPageCopy.capabilities.title
    static let detail = "Turn on what the tasks here can use. You set up accounts and keys once, in"
    static let emptyDetail = "Add a skill, an account or a tool, and the tasks here can use it. You find them in"
    static let allCapabilities = "All capabilities"
    static let add = WorkspaceSectionPageCopy.capabilities.addTitle
    static let addAnother = "Add another connection"
    static let setUp = "Set up"
    static let seeAll = "See all settings"
    static let makeDefault = "Make default"
    static let update = "Update"
    static let defaultBadge = "Default"
    static let alwaysOn = "Always on"
    static let alwaysOnHelp = "It belongs to this workspace. Open it to change or delete it."
    static let projectsNote = "Tasks look here first. This does not stop them from reading other projects."
    static let projectsExample = "For example: ENG, OPS"
    static let saveAgain = "Save again"
    static let discard = "Discard"
    static let makeDefaultHelp = "Tasks use the default unless you name another one"
    static let updateHelp = "Tasks cannot use it here before the update"
    static let noConnectionOn = "It is on, but no connection is on here. Turn one on, or turn it off."
    static let noConnection = "It is on, but it has no connection. Set one up, or turn it off."

    typealias Connection = WorkspaceCapabilityGroup.Connection

    /// The sentence at the top of the page. Two of the four lead to the link to
    /// All capabilities.
    static func pageDetail(isEmpty: Bool, isArchived: Bool) -> String {
        if isArchived { return WorkspaceSectionPageCopy.capabilities.detail(isEmpty: isEmpty, isArchived: true) }
        return isEmpty ? emptyDetail : detail
    }

    /// The line under a capability that has more than one connection.
    static func detail(of group: WorkspaceCapabilityGroup) -> String {
        if let obstacle = obstacle(group.item.obstacle) { return obstacle }
        if group.isOnWithoutConnection { return group.connections.isEmpty ? noConnection : noConnectionOn }
        // One that no task gets is no choice.
        let on = group.usable
        guard on.count > 1, let main = on.first(where: \.isDefault) else { return group.item.detail }
        return "Tasks use \(main.name) unless you name \(on.count > 2 ? "another one" : "the other one")"
    }

    /// The line under a capability that shows its one connection in its own row.
    static func detail(of group: WorkspaceCapabilityGroup, merging connection: Connection) -> String {
        if let obstacle = obstacle(group.item.obstacle) ?? connection.obstacle?.sentence { return obstacle }
        // A connection named like its capability would say the same word twice.
        let saysMore = !isSameName(connection.name, group.item.name)
        let name = saysMore ? connection.name : ""
        guard let elsewhere = connection.elsewhere else { return name.isEmpty ? group.item.detail : name }
        return joined([name.isEmpty ? connection.shownAddress : name, places(elsewhere)])
    }

    /// The line under a connection below its capability.
    static func detail(of connection: Connection) -> String {
        if let obstacle = connection.obstacle { return obstacle.sentence }
        guard let elsewhere = connection.elsewhere else { return connection.shownAddress }
        return joined([connection.shownAddress, places(elsewhere)])
    }

    /// Why tasks do not get something that is on.
    static func obstacle(_ obstacle: WorkspaceCapabilityFacts.Obstacle?) -> String? {
        switch obstacle {
        case .awaitsUpdate: PluginsSurfacePresentation.awaitsUpdateMessage
        case .missing: "It is on, but this Mac does not have it any more"
        case .hidden: "A policy hides it, so tasks cannot use it"
        case .stopped: "A policy stops it, so tasks cannot use it"
        case .connection(let obstacle): obstacle.sentence
        case nil: nil
        }
    }

    /// Two workspaces by name, more as a number.
    static func places(_ workspaces: [String]) -> String {
        switch workspaces.count {
        case 0: "Off everywhere"
        case 1, 2: "In " + workspaces.joined(separator: " and ")
        default: "In \(workspaces.count) workspaces"
        }
    }

    static func switchHelp(isOn: Bool, workspace: String, connection: Connection? = nil) -> String {
        if isOn { return "Turn off in \(workspace). A task that runs now keeps it." }
        let turnOn = "Turn on in \(workspace), from the next run."
        guard let elsewhere = connection?.elsewhere, !elsewhere.isEmpty else { return turnOn }
        return "\(turnOn) It is the same connection, with the same key, as \(places(elsewhere).lowercasedFirst)."
    }

    static func defaultHelp(_ name: String) -> String { "Tasks use \(name) unless you name another one" }

    /// What stands in the empty field of the projects.
    static func projectsPrompt(_ projects: WorkspaceCapabilityFacts.Projects) -> String {
        projects.everywhere.isEmpty ? projectsExample : "\(projects.everywhere), as everywhere"
    }

    /// Under the row of a connection whose projects were refused after their
    /// field was gone. It gives the text back.
    static func unsavedProjects(_ projects: WorkspaceShellCapabilityRows.UnsavedProjects) -> String {
        projects.text.isEmpty
            ? "Projects not removed. \(projects.reason)"
            : "Projects not saved: \(projects.text). \(projects.reason)"
    }

    static func connectionSummary(_ connection: Connection) -> String {
        [connection.name, connection.shownAddress].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    static func otherConnections(_ count: Int, hasOwn: Bool) -> String {
        hasOwn
            ? "Use another connection (\(count))"
            : "Use one of the \(count) connections of other workspaces"
    }

    static func foldedCapabilities(_ count: Int) -> String { "\(count) more that are off here" }

    /// Whether a connection is only called after its capability, such as "Jira"
    /// in "Jira Workflow".
    static func isSameName(_ one: String, _ other: String) -> Bool {
        func words(_ name: String) -> [Substring] {
            name.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0 != "workflow" && $0 != "api" }
        }
        return words(one) == words(other)
    }

    private static func joined(_ parts: [String]) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: " \u{00B7} ")
    }
}

private extension String {
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}
