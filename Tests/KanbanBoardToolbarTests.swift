import Testing
import Foundation
@testable import ASTRA

/// The pure pieces of the board's menus and titles.
@Suite("KanbanBoardToolbar")
struct KanbanBoardToolbarTests {

    @Test("KanbanCategory keyboard shortcuts are 1–5 in lifecycle order")
    func keyboardShortcutsAreLifecycleOrder() {
        // The per-card context-menu shortcuts rely on this ordering. If
        // anyone reshuffles, users' muscle memory breaks. Compared via
        // the underlying character because KeyEquivalent is opaque.
        let expected: [(KanbanCategory, Character)] = [
            (KanbanCategory.drafts,  "1"),
            (KanbanCategory.queued,  "2"),
            (KanbanCategory.running, "3"),
            (KanbanCategory.review,  "4"),
            (KanbanCategory.done,    "5")
        ]
        for (category, char) in expected {
            #expect(category.keyboardMoveShortcut.character == char,
                    "\(category) shortcut drifted from \(char)")
        }
    }

    @Test("Kanban task cards collapse adjacent duplicate titles")
    func taskCardsCollapseAdjacentDuplicateTitles() {
        let repeated = "Create 3D 2x2 Rubik's Cube websiteCreate 3D 2x2 Rubik's Cube website"

        #expect(KanbanTaskCardView.displayTitle(for: repeated) == "Create 3D 2x2 Rubik's Cube website")
        #expect(KanbanTaskCardView.displayTitle(for: "Create 2030 agent landscape slide deck") == "Create 2030 agent landscape slide deck")
    }
}
