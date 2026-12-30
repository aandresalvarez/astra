import AppKit
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
@testable import ASTRA

/// The keys of the real panel, with and without workspace navigation. The
/// selected row is read by opening it: that is what it is for.
@Suite("Search panel keys", .serialized)
@MainActor
struct SearchPanelKeysTests {
    /// Newest first. Each one also has "report" in its goal.
    private static let titles = [
        "Weekly report", "Monthly report", "Clean the table", "Compare exports", "Answer the review",
        "Check load times", "Summarize tickets", "Draft the plan", "Rename columns", "Follow up",
        "Notes", "Agenda"
    ]

    @Test("Return opens the first row: a task before typing, a workspace when one matches", arguments: [false, true])
    func returnOpensTheFirstRow(usesWorkspaceShell: Bool) throws {
        try withPanel(usesWorkspaceShell) { panel in
            try expect(panel, opens: ["task Weekly report"], after: [.enter])
        }
        try withPanel(usesWorkspaceShell) { panel in
            panel.type("report")
            try expect(panel, opens: ["workspace Reports"], after: [.enter])
        }
    }

    @Test("The arrows go through the workspaces to the tasks, and the caret stays", arguments: [false, true])
    func arrowsMoveTheSelection(usesWorkspaceShell: Bool) throws {
        try withPanel(usesWorkspaceShell) { panel in
            panel.type("report")
            let editor = try #require(panel.window.firstResponder as? NSTextView)
            for key in [SearchPanelFixture.Key.down, .down, .up] {
                try panel.press(key)
                panel.settle()
                #expect(editor.selectedRange() == NSRange(location: 6, length: 0))
                #expect(panel.searchFieldHoldsKeyboard)
            }
            // The field writes its text again on Return. The row must stay.
            try expect(panel, opens: ["task Weekly report"], after: [.enter])
        }
    }

    @Test("The selection stops at both ends, and the list follows it", arguments: [false, true])
    func endsAndScrolling(usesWorkspaceShell: Bool) throws {
        try withPanel(usesWorkspaceShell) { panel in
            panel.type("report")
            let list = try panel.scrollView()
            #expect(list.documentVisibleRect.minY == 0)
            for _ in 0..<20 { try panel.press(.down) }
            panel.settle { list.documentVisibleRect.minY > 0 }
            #expect(list.documentVisibleRect.minY > 0)

            for _ in 0..<20 { try panel.press(.up) }
            panel.settle { list.documentVisibleRect.minY < 1 }
            #expect(list.documentVisibleRect.minY < 1, "the first heading is in sight again")

            for _ in 0..<20 { try panel.press(.down) }
            // Twelve tasks and one workspace match.
            try expect(panel, opens: ["task Agenda"], after: [.enter])
        }
    }

    @Test("Another text starts again at the first row", arguments: [false, true])
    func typingStartsAgain(usesWorkspaceShell: Bool) throws {
        try withPanel(usesWorkspaceShell) { panel in
            panel.type("rep")
            try panel.press(.down)
            panel.settle()
            panel.type("ort")
            try expect(panel, opens: ["workspace Reports"], after: [.enter])
        }
        try withPanel(usesWorkspaceShell) { panel in
            panel.type("report")
            try panel.press(.down)
            panel.settle()
            // A space is not another search.
            panel.type(" ")
            try expect(panel, opens: ["task Weekly report"], after: [.enter])
        }
    }

    @Test("Return without a match opens nothing and leaves the panel open", arguments: [false, true])
    func nothingFound(usesWorkspaceShell: Bool) throws {
        try withPanel(usesWorkspaceShell) { panel in
            panel.type("nothing like this")
            try expect(panel, opens: [], after: [.down, .up, .enter])
            #expect(panel.model.isSearchActive)
        }
    }

    @Test("An input method that is composing keeps the arrows and Return", arguments: [false, true])
    func composingKeepsTheKeys(usesWorkspaceShell: Bool) throws {
        try withPanel(usesWorkspaceShell) { panel in
            panel.type("report")
            let editor = try #require(panel.window.firstResponder as? NSTextView)
            // A space, so that the end of the composition is not another search
            // that starts again at the first row.
            editor.setMarkedText(
                " ", selectedRange: NSRange(location: 1, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            panel.settle()
            #expect(editor.hasMarkedText())
            try panel.press(.down)
            panel.settle()
            try panel.press(.enter)
            panel.settle()
            #expect(panel.model.opened.isEmpty)
            #expect(panel.model.isSearchActive)

            editor.unmarkText()
            panel.settle()
            try expect(panel, opens: ["workspace Reports"], after: [.enter])
        }
    }

    // MARK: Fixtures

    private func withPanel(_ usesWorkspaceShell: Bool, _ check: (SearchPanelFixture) throws -> Void) throws {
        let workspaces = ["Reports", "Sample data"].map { Workspace(name: $0, primaryPath: "/tmp/example") }
        let tasks = Self.titles.enumerated().map { index, title in
            let task = AgentTask(title: title, goal: "For the report", workspace: workspaces[1])
            task.status = .completed
            task.createdAt = .distantPast
            task.updatedAt = Date(timeIntervalSince1970: TimeInterval(1_000_000 - index * 60))
            task.completedAt = task.updatedAt
            return task
        }
        let panel = SearchPanelFixture(content: .init(
            tasks: tasks, workspaces: workspaces, usesWorkspaceShell: usesWorkspaceShell
        ))
        defer { panel.tearDown() }
        panel.model.isSearchActive = true
        panel.settle { panel.searchFieldHoldsKeyboard }
        #expect(panel.searchFieldHoldsKeyboard)
        try check(panel)
    }

    /// Presses the keys and compares everything the panel opened so far.
    private func expect(
        _ panel: SearchPanelFixture, opens expected: [String], after keys: [SearchPanelFixture.Key],
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        for key in keys {
            try panel.press(key)
            panel.settle()
        }
        #expect(panel.model.opened == expected, sourceLocation: sourceLocation)
    }
}
