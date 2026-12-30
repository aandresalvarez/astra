import SwiftUI
import ASTRAModels

/// The two letters and the color that stand for a workspace. Both are derived
/// from the name and the id, so nothing is stored for them.
enum WorkspaceIdentity {
    /// First letters of the first two words. Numbers count only when there is
    /// no second word.
    static func letters(for name: String) -> String {
        var words = name.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let named = words.filter { Int($0) == nil }
        if named.count > 1 { words = named }
        guard let first = words.first else { return "?" }
        let letters = words.count > 1 ? "\(first.prefix(1))\(words[1].prefix(1))" : String(first.prefix(2))
        return letters.uppercased()
    }

    /// Stable across launches: `hashValue` is seeded per process.
    static func tintIndex(for id: UUID) -> Int {
        let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
        return bytes.reduce(0) { ($0 &* 31 &+ Int($1)) & 0xFFFF } % tints.count
    }

    static func tint(for id: UUID) -> Color { tints[tintIndex(for: id)] }

    static let tints: [Color] = [
        Stanford.lagunita, Stanford.plum, Stanford.paloAltoGreen, Stanford.workspaceTileBlue
    ]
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
    let name: String
    let id: UUID
    var size: CGFloat = 22

    init(name: String, id: UUID, size: CGFloat = 22) {
        self.name = name
        self.id = id
        self.size = size
    }

    init(workspace: Workspace, size: CGFloat = 22) {
        self.init(name: workspace.name, id: workspace.id, size: size)
    }

    var body: some View {
        Text(WorkspaceIdentity.letters(for: name))
            .font(.system(size: size * 0.46, weight: .bold))
            .foregroundStyle(Stanford.workspaceTileText)
            .frame(width: size, height: size)
            .background(
                WorkspaceIdentity.tint(for: id),
                in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}
