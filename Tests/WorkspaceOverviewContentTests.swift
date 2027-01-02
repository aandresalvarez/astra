import CoreGraphics
import SwiftUI
import Testing
@testable import ASTRA

@Suite("Workspace overview cards")
struct WorkspaceOverviewContentTests {
    private func cards(
        instructions: String = "",
        memoryCount: Int = 0,
        capabilities: WorkspaceOverviewCapabilities? = WorkspaceOverviewCapabilities(),
        folders: [String] = ["sample-data-lake"],
        apps: [String] = []
    ) -> [WorkspaceOverviewCard] {
        WorkspaceOverviewCards.cards(
            instructions: instructions,
            memoryCount: memoryCount,
            capabilities: capabilities,
            folders: folders,
            apps: apps
        )
    }

    // MARK: Cards

    @Test("An empty workspace says what each page is for, and does not count what is missing")
    func emptyWorkspace() {
        let cards = cards()
        #expect(cards.map(\.section) == [.context, .capabilities, .files])
        #expect(cards.map(\.verb) == ["Write", "Add", "Open"])
        #expect(cards.map(\.isInvitation) == [true, true, false])
        #expect(cards.allSatisfy { !$0.lines.isEmpty })

        let text = cards.flatMap(\.lines).joined(separator: " ").lowercased()
        for word in ["no ", "none", "0", "missing", "needs", "setup", "yet", "not "] {
            #expect(!text.contains(word), "\"\(word)\" makes an empty workspace read as unfinished setup")
        }
    }

    @Test("The Files card says where new tasks start, and not in an archived workspace")
    func newTaskFolder() {
        let folder = WorkspaceNewTaskFolder(path: "/example/fix-login", kind: .worktree)
        let cards = WorkspaceOverviewCards.cards(
            instructions: "", memoryCount: 0, capabilities: nil, folders: ["site"], newTaskFolder: folder, apps: ["Notes"]
        )
        #expect(cards.filter { $0.newTaskFolder != nil }.map(\.section) == [.files])
        #expect(WorkspaceOverviewCards.forReading(cards).allSatisfy { $0.newTaskFolder == nil })
    }

    @Test("A workspace in use shows what it has")
    func fullWorkspace() {
        let cards = cards(
            instructions: "Run the tests before opening a pull request.",
            memoryCount: 3,
            capabilities: WorkspaceOverviewCapabilities(names: ["Example Cloud", "GitHub"]),
            folders: ["sample-data-lake", "docs"],
            apps: ["Release checklist"]
        )
        #expect(cards.map(\.section) == [.context, .capabilities, .files, .apps])
        #expect(cards.map(\.verb) == ["Edit", "See all", "Open", "See all"])
        #expect(cards.map(\.lines) == [
            ["Run the tests before opening a pull request."],
            ["Example Cloud, GitHub"],
            ["sample-data-lake", "docs"],
            ["Release checklist"]
        ])
        #expect(cards.allSatisfy { !$0.isInvitation })
    }

    @Test("Capabilities that are not loaded yet are not reported as none")
    func capabilitiesNotLoaded() throws {
        let card = try #require(cards(capabilities: nil).first { $0.section == .capabilities })
        #expect(card.lines.isEmpty)
        #expect(!card.isInvitation)
    }

    @Test("Capabilities without a name still count", arguments: [
        (["GitHub"], 2, "GitHub and 2 more"),
        ([], 1, "1 capability is on"),
        ([], 2, "2 capabilities are on")
    ])
    func unlistedCapabilities(names: [String], unlisted: Int, expected: String) throws {
        let capabilities = WorkspaceOverviewCapabilities(names: names, unlistedCount: unlisted)
        let card = try #require(cards(capabilities: capabilities).first { $0.section == .capabilities })
        #expect(card.lines == [expected])
        #expect(card.verb == "See all")
    }

    @Test("Remembered facts alone are context too", arguments: [(1, "1 remembered fact"), (4, "4 remembered facts")])
    func factsWithoutInstructions(count: Int, expected: String) throws {
        let card = try #require(cards(instructions: " \n ", memoryCount: count).first)
        #expect(card.lines == [expected])
        #expect(card.verb == "Edit")
    }

    @Test("A long list ends in a count of at least two")
    func longLists() throws {
        let three = try #require(cards(folders: ["a", "b", "c"]).last)
        #expect(three.lines == ["a", "b", "c"])
        let four = try #require(cards(folders: ["a", "b", "c", "d"]).last)
        #expect(four.lines == ["a", "b", "2 more"])
    }

    // MARK: The start of the instructions

    @Test("Markdown marks do not show in the context preview", arguments: [
        ("# Working rules", "Working rules"),
        ("- **Run** the _tests_ first", "Run the tests first"),
        ("1. Use `make lint`", "Use make lint"),
        ("> - [ ] Link the [ticket](https://example.org/1)", "Link the ticket"),
        ("```sh\nmake test\n```", "make test"),
        ("Title\n=====\n\n---\nText", "Title\nText"),
        ("| Table | Owner |\n|---|---|\n| a | b |", "Table · Owner\na · b"),
        ("Keep snake_case_names and C# as they are", "Keep snake_case_names and C# as they are"),
        ("#hashtag stays", "#hashtag stays"),
        ("First\r\n\r\nSecond", "First\nSecond"),
        ("  \n\n", ""),
        ("", "")
    ])
    func previewIsPlainText(markdown: String, expected: String) {
        #expect(WorkspaceContextPreview.text(from: markdown) == expected)
    }

    @Test("The preview shows the first lines only, and ends at a word")
    func previewIsShort() {
        let lines = (1...20).map { "- rule \($0)" }.joined(separator: "\n")
        #expect(WorkspaceContextPreview.text(from: lines) == "rule 1\nrule 2\nrule 3\nrule 4")

        let paragraph = Array(repeating: "sentence", count: 100).joined(separator: " ")
        let preview = WorkspaceContextPreview.text(from: paragraph)
        #expect(preview.count <= WorkspaceContextPreview.maximumLength + 1)
        #expect(preview.hasSuffix("sentence…"))
    }

    @Test("Only the start of a very long text is read")
    func previewReadsOnlyTheStart() {
        let start = "Run the tests. "
        let long = "\n\n" + String(repeating: start, count: 200_000)
        let excerpt = WorkspaceContextPreview.excerpt(of: long)
        #expect(excerpt.count == WorkspaceContextPreview.sourceLimit)
        #expect(WorkspaceContextPreview.text(from: long) == WorkspaceContextPreview.text(from: String(excerpt)))
    }

    // MARK: Columns

    @Test("Cards share a row while they fit, and leave no gap when they do not", arguments: [
        (3, 880, 3), (3, 688, 3), (3, 687, 1), (3, 320, 1),
        (4, 922, 4), (4, 880, 2), (4, 454, 2), (4, 453, 1),
        (1, 880, 1), (0, 880, 1), (3, 0, 1)
    ])
    func columns(cards: Int, width: Int, expected: Int) {
        #expect(WorkspaceOverviewCardColumns.count(cards: cards, width: CGFloat(width)) == expected)
    }

    @Test("Under a narrow width the cards are one under the other")
    @MainActor
    func cardsStack() {
        let content = cards(folders: ["sample-data-lake", "docs"])
        let grid = WorkspaceOverviewCardGrid {
            ForEach(content) { WorkspaceOverviewCardView(card: $0) {} }
        }
        let controller = NSHostingController(rootView: grid)
        let wide = controller.sizeThatFits(in: CGSize(width: 880, height: 2_000))
        let narrow = controller.sizeThatFits(in: CGSize(width: 400, height: 2_000))
        #expect(wide.width == 880)
        #expect(narrow.width == 400)
        #expect(narrow.height > wide.height * 2)
    }
}
