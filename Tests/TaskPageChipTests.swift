import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Page in the composer")
@MainActor
struct TaskPageChipTests {
    private typealias Chip = TaskPageChipState

    @Test("The page that the task has comes before an offer, and nobody asks for the offer then")
    func ownPageFirst() {
        for state in [TaskPageState.idle, .working, .paused, .signIn] {
            var asked = false
            func canOffer() -> Bool { asked = true; return true }
            #expect(Chip.resolve(given: state, canOffer: canOffer()) == .given(state))
            #expect(!asked)
        }
        #expect(Chip.resolve(given: nil, canOffer: true) == .offer)
        #expect(Chip.resolve(given: nil, canOffer: false) == nil)
    }

    @Test("Only a page at rest can be taken back here")
    func remove() {
        #expect(Chip.given(.idle).canRemove)
        for chip in [Chip.offer, .given(.working), .given(.paused), .given(.signIn)] {
            #expect(!chip.canRemove)
        }
    }

    @Test("A given page says what happens on it, and an offer does not")
    func notes() {
        #expect(Chip.offer.note == nil)
        #expect(Chip.given(.idle).note == nil)
        #expect(Chip.given(.working).note == "in use")
        #expect(Chip.given(.paused).note == "you have control")
        #expect(Chip.given(.signIn).note == "needs you")
    }

    @Test("The words follow the name of the page")
    func words() {
        let address = "https://example.org/reports/12"
        #expect(Chip.offer.title(page: "Report 12", address: address) == "Let this task use Report 12")
        #expect(Chip.offer.title(page: "", address: address) == "Let this task use example.org")
        #expect(Chip.offer.title(page: "", address: "") == "Let this task use the new page")
        #expect(Chip.given(.working).title(page: "Report 12", address: address) == "Report 12")
        #expect(Chip.given(.idle).title(page: "", address: "") == "New page")
        #expect(Chip.removeLabel(page: "Report 12", address: address) == "Remove Report 12")
        #expect(Chip.removeLabel(page: "", address: "") == "Remove the new page")
        #expect(Chip.offer.help == "The agent sees a page only when you add it")
        #expect(Chip.given(.idle).help == "Show this page")
    }

    @Test("A page stays in its workspace")
    func workspace() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let reports = Workspace(name: "Example reports", primaryPath: "")
        let site = Workspace(name: "Example site", primaryPath: "")
        container.mainContext.insert(reports)
        container.mainContext.insert(site)
        let owner = ShelfFilesOwner(id: reports.id, ownerID: reports.persistentModelID)
        #expect(TaskPageComposerLine.fits(reports, owner))
        #expect(!TaskPageComposerLine.fits(site, owner))
        #expect(!TaskPageComposerLine.fits(nil, owner))
        #expect(TaskPageComposerLine.fits(nil, .unscoped))
    }

    @Test("Both composers have the line above their attachments")
    func placed() throws {
        let root = try TestRepositoryRoot.resolve()
        for (file, line) in [
            ("TaskMainView.swift", "TaskPageComposerLine(task: task"),
            ("ChatPanelView.swift", "NewTaskPageComposerLine(workspace: workspace)")
        ] {
            let source = try String(contentsOf: root.appendingPathComponent("Astra/Views/\(file)"), encoding: .utf8)
            let place = try #require(source.range(of: line))
            let composer = try #require(source.range(of: "func composerView(") ?? source.range(of: "var composerView: some View"))
            let attachments = try #require(source.range(
                of: "if !attachedFiles.isEmpty {", range: composer.upperBound..<source.endIndex))
            #expect(composer.lowerBound < place.lowerBound && place.upperBound < attachments.lowerBound)
        }
    }
}
