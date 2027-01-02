import Foundation
import ASTRAModels

/// The letters and the color while a person chooses them, before they are saved.
struct WorkspaceTileChoice: Equatable, Sendable {
    /// What was typed. Nil: the letters follow the name. Empty: the field was
    /// cleared, and the tile shows the letters of the name.
    private(set) var typedLetters: String?
    /// Nil until the control shows a color, so a sheet without the control
    /// chooses nothing.
    var color: WorkspaceTileColor?

    init() {}

    /// What the workspace has now.
    init(_ workspace: Workspace) {
        let letters = WorkspaceIdentity.cleaned(workspace.tileLetters ?? "")
        typedLetters = letters.isEmpty ? nil : letters
        color = WorkspaceTileLook(workspace).color
    }

    /// The text of the field. A name without letters gives none.
    func text(name: String) -> String {
        typedLetters ?? WorkspaceIdentity.cleaned(WorkspaceIdentity.letters(for: name))
    }

    /// Typing what is there already chooses nothing: the field also writes when
    /// it only gets the focus.
    mutating func type(_ text: String, name: String) {
        let letters = WorkspaceIdentity.cleaned(text)
        if letters != self.text(name: name) { typedLetters = letters }
    }

    func look(name: String, automaticColor: WorkspaceTileColor) -> WorkspaceTileLook {
        WorkspaceTileLook(
            letters: WorkspaceIdentity.letters(chosen: typedLetters, name: name), color: color ?? automaticColor
        )
    }

    /// Letters equal to those of the name are no choice: a later name still
    /// changes them.
    func lettersToStore(name: String) -> String? {
        guard let typedLetters, !typedLetters.isEmpty,
              typedLetters != WorkspaceIdentity.letters(for: name) else { return nil }
        return typedLetters
    }

    func isAutomatic(name: String, automaticColor: WorkspaceTileColor) -> Bool {
        lettersToStore(name: name) == nil && (color ?? automaticColor) == automaticColor
    }

    mutating func useAutomatic(color automaticColor: WorkspaceTileColor) {
        typedLetters = nil
        color = automaticColor
    }

    /// Writes the choice, and says whether it changed something. A color that
    /// was not touched stays as it is stored: a later version can have written
    /// a name that this one does not know.
    @MainActor
    @discardableResult
    func apply(to workspace: Workspace) -> Bool {
        let before = (workspace.tileLetters, workspace.tileColorName)
        let letters = lettersToStore(name: workspace.name)
        if workspace.tileLetters != letters { workspace.tileLetters = letters }
        if let color, color != WorkspaceTileLook(workspace).color {
            let isAutomatic = color == WorkspaceIdentity.automaticColor(for: workspace.id)
            workspace.tileColorName = isAutomatic ? nil : color.rawValue
        }
        return before != (workspace.tileLetters, workspace.tileColorName)
    }
}

/// The other workspaces in use, for a choice that keeps the tiles apart.
struct WorkspaceTileNeighbors: Equatable, Sendable {
    struct Neighbor: Equatable, Sendable {
        let name: String
        let look: WorkspaceTileLook
    }

    let all: [Neighbor]

    init(_ all: [Neighbor]) {
        self.all = all
    }

    @MainActor
    init(_ workspaces: [Workspace], except workspace: Workspace? = nil) {
        all = workspaces
            .filter { $0.isLive && !$0.isArchived && $0 !== workspace }
            .map { Neighbor(name: $0.name, look: WorkspaceTileLook($0)) }
    }

    /// The first one by name that shows the same letters.
    func name(with letters: String) -> String? {
        all.filter { $0.look.letters == letters }.map(\.name)
            .min { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The color for a new workspace: the one that the fewest others have.
    var freshColor: WorkspaceTileColor {
        let used = Dictionary(grouping: all, by: \.look.color).mapValues(\.count)
        return WorkspaceTileColor.automatic.min { used[$0, default: 0] < used[$1, default: 0] } ?? .green
    }
}

enum WorkspaceTileWords {
    static let title = "Letters and color"
    static let automatic = "The letters come from the name. You can change them."
    static let empty = "Use one or two letters."

    static func alsoUsed(by name: String, _ letters: String) -> String {
        "\(name) also uses \(letters). You can change the letters."
    }

    /// The line under the control. It informs and never stops anything.
    static func note(for choice: WorkspaceTileChoice, name: String, neighbors: WorkspaceTileNeighbors) -> String? {
        if choice.typedLetters?.isEmpty == true { return empty }
        let letters = choice.text(name: name)
        if !letters.isEmpty, let other = neighbors.name(with: letters) { return alsoUsed(by: other, letters) }
        return choice.lettersToStore(name: name) == nil ? automatic : nil
    }
}
