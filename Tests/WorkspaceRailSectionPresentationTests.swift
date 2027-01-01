import Testing
@testable import ASTRA

/// What the details of a task say of its branch and its outputs.
@Suite("Workspace Rail Section Presentation")
struct WorkspaceRailSectionPresentationTests {
    private typealias Rail = WorkspaceRailSectionPresentation

    @MainActor
    @Test("A clean published feature branch keeps Create PR")
    func cleanPublishedBranchKeepsPullRequestAction() {
        let viewModel = WorkspaceGitViewModel()
        viewModel.currentBranch = "feature/report"
        viewModel.hasRemote = true
        viewModel.hasUpstream = true
        #expect(viewModel.canStartPullRequest)
        var facts = Rail.EnvironmentFacts(branch: viewModel.currentBranch)
        facts.canStartPullRequest = viewModel.canStartPullRequest
        #expect(Rail.footerActions(facts) == ["Create PR"])
        #expect(WorkspaceGitPanelPresentation.footerActions(for: viewModel) == Rail.footerActions(facts))

        facts.openPullRequestLabel = "#42"
        viewModel.openPullRequest = .init(number: 42, url: "https://github.com/example/repo/pull/42",
                                         title: "Report", isDraft: false, state: "OPEN")
        #expect(Rail.footerActions(facts).isEmpty)
        #expect(WorkspaceGitPanelPresentation.footerActions(for: viewModel) == Rail.footerActions(facts))
        facts.openPullRequestLabel = nil
        viewModel.openPullRequest = nil
        viewModel.hasUpstream = false
        facts.canStartPullRequest = viewModel.canStartPullRequest
        #expect(!facts.canStartPullRequest)
        #expect(Rail.footerActions(facts).isEmpty)
        #expect(WorkspaceGitPanelPresentation.footerActions(for: viewModel) == Rail.footerActions(facts))
    }

    @Test("The steps of a branch appear only when something is actionable")
    func footerAppearsOnlyWhenActionable() {
        #expect(Rail.footerActions(.init(branch: "main")) == [])
        #expect(Rail.footerActions(.init(branch: "main", changedFileCount: 3)) == ["Commit & push", "Create PR"])

        var ahead = Rail.EnvironmentFacts(branch: "main", aheadCount: 2)
        #expect(Rail.footerActions(ahead) == ["Push", "Create PR"])
        ahead.openPullRequestLabel = "#552 · draft"
        #expect(Rail.footerActions(ahead) == ["Push"])

        #expect(Rail.footerActions(.init(branch: "main", openPullRequestLabel: "#552 · draft")) == [])
        #expect(Rail.footerActions(.init(changedFileCount: 5)) == [])
    }

    @Test("A row of the details takes one line, smaller than the conversation")
    func rowDensity() {
        #expect(Rail.Layout.rowTitleFontSize == 13)
        #expect(Rail.Layout.rowValueFontSize == 12)
        #expect(Rail.Layout.rowHeight == 30)
        #expect(Rail.Layout.leadingIconFontSize == 13)
        #expect(Rail.Layout.rowTitleFontSize < Stanford.chatBodyPointSize)
    }

    @Test("Each destination of an output has its symbol")
    func outputSymbols() {
        let destinations: [Rail.OutputDestination] = [.files, .browser, .query, .none]
        #expect(destinations.map(\.systemImage) == ["doc.text", "globe", "tablecells", "doc"])
    }

    @Test("Duplicate output names lead with their folder")
    func duplicateOutputNamesLeadWithTheirFolder() {
        let facts = Rail.OutputFacts(files: [
            Rail.OutputFile(path: "/tmp/task/a/README.md"),
            Rail.OutputFile(path: "/tmp/task/b/readme.md"),
            Rail.OutputFile(path: "/tmp/task/notes.md")
        ])
        #expect(facts.files.map { Rail.outputDisplayName($0.path, duplicateBasenames: facts.duplicateNames) }
            == ["a/README.md", "b/readme.md", "notes.md"])
    }
}
