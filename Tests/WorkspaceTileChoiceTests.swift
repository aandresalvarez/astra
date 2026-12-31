import AppKit
import SwiftUI
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("Letters and color of a workspace")
@MainActor
struct WorkspaceTileChoiceTests {
    private func workspace(_ name: String = "Example reports", letters: String? = nil, color: String? = nil) -> Workspace {
        let workspace = Workspace(name: name, primaryPath: "")
        workspace.tileLetters = letters
        workspace.tileColorName = color
        return workspace
    }

    private func otherColor(than color: WorkspaceTileColor) -> WorkspaceTileColor {
        color == .purple ? .green : .purple
    }

    // MARK: Letters

    @Test("What a person types becomes at most two letters or digits, in upper case", arguments: [
        (" ab ", "AB"), ("a", "A"), ("abc", "AB"), ("a b", "AB"), ("7", "7"), ("r2d2", "R2"),
        ("é", "É"), ("e\u{301}u", "E\u{301}U"), ("ñandú", "ÑA"), ("ßa", "SS"), ("日本語", "日本"),
        ("🎉", ""), ("🎉x", "X"), ("👩‍👩‍👧a1", "A1"), ("1️⃣", ""), ("-_.", ""), ("   ", ""), ("", "")
    ])
    func cleanedLetters(typed: String, expected: String) {
        #expect(WorkspaceIdentity.cleaned(typed) == expected)
        #expect(WorkspaceIdentity.cleaned(typed).count <= 2)
    }

    @Test("Chosen letters win, and without usable ones the tile has those of the name")
    func chosenLetters() {
        #expect(WorkspaceIdentity.letters(chosen: "x1", name: "Example reports") == "X1")
        for nothing in [nil, "", "  ", "🎉"] as [String?] {
            #expect(WorkspaceIdentity.letters(chosen: nothing, name: "Example reports") == "ER")
        }
        #expect(WorkspaceIdentity.letters(chosen: nil, name: "ß ß").count == 2)
        #expect(WorkspaceTileLook(workspace(letters: "x1")).letters == "X1")
        #expect(WorkspaceTileLook(workspace()).letters == "ER")
    }

    @Test("Letters that nobody changed follow a new name, and chosen ones stay")
    func renameAfter() {
        let automatic = workspace(), chosen = workspace()
        var typed = WorkspaceTileChoice(chosen)
        typed.type("zz", name: chosen.name)
        typed.apply(to: chosen)
        WorkspaceTileChoice(automatic).apply(to: automatic)
        for workspace in [automatic, chosen] { workspace.name = "Sample site" }
        #expect(WorkspaceTileLook(automatic).letters == "SS")
        #expect(WorkspaceTileLook(chosen).letters == "ZZ")
    }

    @Test("Letters equal to those of the name are stored as no choice")
    func equalToAutomatic() {
        let workspace = workspace(letters: "ZZ")
        var choice = WorkspaceTileChoice(workspace)
        choice.type("er", name: workspace.name)
        #expect(choice.lettersToStore(name: workspace.name) == nil)
        #expect(choice.apply(to: workspace))
        #expect(workspace.tileLetters == nil)
        #expect(!choice.apply(to: workspace))
    }

    @Test("An empty field shows the letters of the name and stores nothing")
    func emptyField() {
        let workspace = workspace(letters: "ZZ")
        var choice = WorkspaceTileChoice(workspace)
        choice.type("", name: workspace.name)
        #expect(choice.text(name: workspace.name).isEmpty)
        #expect(choice.look(name: workspace.name, automaticColor: .teal).letters == "ER")
        choice.apply(to: workspace)
        #expect(workspace.tileLetters == nil)
    }

    @Test("A field that only gets the focus chooses nothing")
    func focusIsNoChoice() {
        var choice = WorkspaceTileChoice()
        choice.type("ER", name: "Example reports")
        #expect(choice.typedLetters == nil)
        #expect(choice.text(name: "Sample site") == "SS")
    }

    // MARK: Color

    @Test("A chosen color shows, and an unknown name gives the automatic one")
    func colorRule() {
        let plain = workspace()
        let automatic = WorkspaceIdentity.automaticColor(for: plain.id)
        #expect(WorkspaceTileLook(plain).color == automatic)
        for color in WorkspaceTileColor.allCases {
            #expect(WorkspaceIdentity.color(named: color.rawValue, id: plain.id) == color)
        }
        for unknown in ["orange", "", "Teal"] {
            #expect(WorkspaceIdentity.color(named: unknown, id: plain.id) == automatic)
        }
    }

    @Test("Gray is only for a choice")
    func automaticIsNeverGray() {
        #expect(!WorkspaceTileColor.automatic.contains(.gray))
        #expect(Set((0..<400).map { _ in WorkspaceIdentity.automaticColor(for: UUID()) })
            == Set(WorkspaceTileColor.automatic))
        let gray = WorkspaceTileNeighbors(
            WorkspaceTileColor.automatic.map { .init(name: "Example", look: .init(letters: "EX", color: $0)) }
        )
        #expect(gray.freshColor != .gray)
    }

    @Test("The automatic color of an id never changes")
    func automaticColorIsStable() throws {
        let known: [(String, Int)] = [
            ("00000000-0000-0000-0000-000000000000", 0),
            ("00000000-0000-0000-0000-000000000001", 1),
            ("00000000-0000-0000-0000-000000000002", 2),
            ("00000000-0000-0000-0000-000000000003", 3)
        ]
        #expect(WorkspaceTileColor.automatic == [.teal, .purple, .green, .blue])
        for (text, place) in known {
            let id = try #require(UUID(uuidString: text))
            #expect(WorkspaceIdentity.automaticColor(for: id) == WorkspaceTileColor.automatic[place])
        }
    }

    @Test("The letters are easy to read on each color, in light and in dark")
    func contrast() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let text = try luminance(of: Stanford.workspaceTileText, appearance)
            for color in WorkspaceTileColor.allCases {
                let tint = try luminance(of: color.tint, appearance)
                let ratio = (max(text, tint) + 0.05) / (min(text, tint) + 0.05)
                #expect(ratio >= 4.5, "\(color.title), \(appearance.rawValue): \(ratio)")
            }
        }
    }

    private func luminance(of color: Color, _ appearance: NSAppearance.Name) throws -> Double {
        var resolved: NSColor?
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
            resolved = NSColor(color).usingColorSpace(.sRGB)
        }
        let srgb = try #require(resolved)
        func channel(_ value: CGFloat) -> Double {
            let value = Double(value)
            return value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(srgb.redComponent) + 0.7152 * channel(srgb.greenComponent)
            + 0.0722 * channel(srgb.blueComponent)
    }

    // MARK: Saving

    @Test("The automatic color is stored as no choice, and an untouched one stays as it is")
    func storedColor() {
        let workspace = workspace()
        let automatic = WorkspaceIdentity.automaticColor(for: workspace.id)
        var choice = WorkspaceTileChoice(workspace)
        choice.color = otherColor(than: automatic)
        #expect(choice.apply(to: workspace))
        #expect(workspace.tileColorName == otherColor(than: automatic).rawValue)
        #expect(!WorkspaceTileChoice(workspace).isAutomatic(name: workspace.name, automaticColor: automatic))

        choice.useAutomatic(color: automatic)
        #expect(choice.isAutomatic(name: workspace.name, automaticColor: automatic))
        #expect(choice.apply(to: workspace))
        #expect(workspace.tileColorName == nil)

        // A later version can have written it.
        workspace.tileColorName = "orange"
        WorkspaceTileChoice(workspace).apply(to: workspace)
        #expect(workspace.tileColorName == "orange")
    }

    // MARK: Neighbors

    @Test("A new workspace gets the color that the fewest others have")
    func freshColor() {
        func neighbors(_ colors: [WorkspaceTileColor]) -> WorkspaceTileNeighbors {
            WorkspaceTileNeighbors(colors.map { .init(name: "Example", look: .init(letters: "EX", color: $0)) })
        }
        #expect(neighbors([]).freshColor == .teal)
        #expect(neighbors([.teal]).freshColor == .purple)
        #expect(neighbors([.teal, .purple, .green]).freshColor == .blue)
        #expect(neighbors([.teal, .teal, .purple, .green, .blue]).freshColor == .purple)
    }

    @Test("Archived workspaces and the one itself are no neighbors")
    func neighborsInUse() {
        let own = workspace("Example one"), other = workspace("Example two"), archived = workspace("Example three")
        archived.archivedAt = Date()
        let neighbors = WorkspaceTileNeighbors([own, other, archived], except: own)
        #expect(neighbors.all.map(\.name) == ["Example two"])
        #expect(neighbors.name(with: "ET") == "Example two")
        #expect(neighbors.name(with: "EO") == nil)
    }

    @Test("The line under the field helps, and says who has the same letters")
    func notes() {
        let neighbors = WorkspaceTileNeighbors([
            .init(name: "Site B", look: .init(letters: "ER", color: .teal)),
            .init(name: "Site A", look: .init(letters: "ER", color: .green))
        ])
        func note(_ typed: String?, _ neighbors: WorkspaceTileNeighbors) -> String? {
            var choice = WorkspaceTileChoice()
            if let typed { choice.type(typed, name: "Example reports") }
            return WorkspaceTileWords.note(for: choice, name: "Example reports", neighbors: neighbors)
        }
        #expect(note(nil, .init([])) == "The letters come from the name. You can change them.")
        #expect(note(nil, neighbors) == "Site A also uses ER. You can change the letters.")
        #expect(note("", neighbors) == "Use one or two letters.")
        #expect(note("zz", neighbors) == nil)
    }

    @Test("The arrow keys go around the colors")
    func arrowKeys() {
        let last = WorkspaceTileColor.allCases.count - 1
        #expect(WorkspaceTileColorPicker.color(after: .teal, by: 1) == .purple)
        #expect(WorkspaceTileColorPicker.color(after: .teal, by: -1) == WorkspaceTileColor.allCases[last])
        #expect(WorkspaceTileColorPicker.color(after: WorkspaceTileColor.allCases[last], by: 1) == .teal)
    }
}
