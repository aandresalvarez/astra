import SwiftUI
import ASTRAModels

/// The two letters and the color that stand for a workspace. They come from the
/// name and the id, so nothing is stored for them until a person chooses.
enum WorkspaceIdentity {
    /// First letters of the first two words. Numbers count only when there is
    /// no second word.
    static func letters(for name: String) -> String {
        var words = name.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let named = words.filter { Int($0) == nil }
        if named.count > 1 { words = named }
        guard let first = words.first else { return "?" }
        let letters = words.count > 1 ? "\(first.prefix(1))\(words[1].prefix(1))" : String(first.prefix(2))
        // Upper case can make a letter longer.
        return String(letters.uppercased().prefix(2))
    }

    /// The letters a person chose, or those of the name.
    static func letters(chosen: String?, name: String) -> String {
        let chosen = cleaned(chosen ?? "")
        return chosen.isEmpty ? letters(for: name) : chosen
    }

    /// What of a typed text can stand on a tile: at most two letters or digits,
    /// as a person counts them.
    static func cleaned(_ text: String) -> String {
        String(text.uppercased().filter(isTileCharacter).prefix(2))
    }

    /// A digit inside a key, as the emoji have it, counts as a number too.
    private static func isTileCharacter(_ character: Character) -> Bool {
        (character.isLetter || character.isNumber)
            && !character.unicodeScalars.contains { $0.properties.generalCategory == .enclosingMark }
    }

    /// Stable across launches: `hashValue` is seeded per process.
    static func automaticColor(for id: UUID) -> WorkspaceTileColor {
        let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
        let colors = WorkspaceTileColor.automatic
        return colors[bytes.reduce(0) { ($0 &* 31 &+ Int($1)) & 0xFFFF } % colors.count]
    }

    /// The color a person chose. Without a choice, or with a name that this
    /// version does not know, it comes from the id.
    static func color(named name: String?, id: UUID) -> WorkspaceTileColor {
        name.flatMap(WorkspaceTileColor.init) ?? automaticColor(for: id)
    }
}

/// The colors of a tile. The raw value is what a workspace stores.
enum WorkspaceTileColor: String, CaseIterable, Identifiable, Sendable {
    case teal, purple, green, blue, gray

    /// The ones that ASTRA gives by itself, in an order that must stay: the id
    /// of a workspace picks one by its place. Gray is only for a person's choice.
    static let automatic: [WorkspaceTileColor] = [.teal, .purple, .green, .blue]

    var id: Self { self }

    var title: String {
        switch self {
        case .teal: "Teal"
        case .purple: "Purple"
        case .green: "Green"
        case .blue: "Blue"
        case .gray: "Gray"
        }
    }

    var tint: Color {
        switch self {
        case .teal: Stanford.lagunita
        case .purple: Stanford.plum
        case .green: Stanford.paloAltoGreen
        case .blue: Stanford.workspaceTileBlue
        case .gray: Stanford.textSecondary
        }
    }
}

/// What a tile shows, as a value: a list that is compared by its values draws
/// again when a person changes the letters or the color.
struct WorkspaceTileLook: Hashable, Sendable {
    let letters: String
    let color: WorkspaceTileColor

    init(letters: String, color: WorkspaceTileColor) {
        self.letters = letters
        self.color = color
    }

    init(name: String, id: UUID, chosenLetters: String? = nil, chosenColor: String? = nil) {
        letters = WorkspaceIdentity.letters(chosen: chosenLetters, name: name)
        color = WorkspaceIdentity.color(named: chosenColor, id: id)
    }

    /// Only for a workspace that is there: it reads the row.
    init(_ workspace: Workspace) {
        self.init(
            name: workspace.name, id: workspace.id,
            chosenLetters: workspace.tileLetters, chosenColor: workspace.tileColorName
        )
    }
}

extension Stanford {
    /// `sky` one step darker in light mode: white letters need 4.5:1.
    static let workspaceTileBlue = Color(light: 0x0072A6, dark: 0x5CB8E8)
    static let workspaceTileText = Color(light: 0xFFFFFF, dark: 0x111111)
    /// One dark teal for both modes, so the bar never reads as content.
    static let workspaceBarBackground = Color(light: workspaceBarHex, dark: workspaceBarHex)
    static let workspaceBarBackgroundNSColor = NSColor.stanford(light: workspaceBarHex, dark: workspaceBarHex)
    private static let workspaceBarHex: UInt = 0x1B4650
}

struct WorkspaceTile: View {
    let look: WorkspaceTileLook
    var size: CGFloat = 22

    init(look: WorkspaceTileLook, size: CGFloat = 22) {
        self.look = look
        self.size = size
    }

    init(workspace: Workspace, size: CGFloat = 22) {
        self.init(look: WorkspaceTileLook(workspace), size: size)
    }

    var body: some View {
        Text(look.letters)
            .font(.system(size: size * 0.46, weight: .bold))
            .foregroundStyle(Stanford.workspaceTileText)
            .frame(width: size, height: size)
            .background(look.color.tint, in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
            .accessibilityHidden(true)
    }
}
